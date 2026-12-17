package discord

import (
	"context"
	"encoding/json"
	"maps"
	"net/http"
	"slices"
	"testing"

	"albedo/cli/internal/tui/screens/screenstate"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/testutil/property"

	tea "charm.land/bubbletea/v2"
	"pgregory.net/rapid"
)

// discordServer stands in for the daemon behind the form: it keeps one bot,
// answers a PATCH with an older ETag with 412, and records what each PATCH
// sent.
type discordServer struct {
	sent  []map[string]any
	etags []string
	bot   daemon.DiscordBot
}

func (s *discordServer) edit(_ context.Context, _ *daemon.Connection, _, etag string, patch daemon.DiscordBotPatch) (daemon.DiscordBot, error) {
	data, err := json.Marshal(patch)
	if err != nil {
		return daemon.DiscordBot{}, err
	}
	var fields map[string]any
	if err := json.Unmarshal(data, &fields); err != nil {
		return daemon.DiscordBot{}, err
	}
	s.sent, s.etags = append(s.sent, fields), append(s.etags, etag)
	if etag != s.bot.ETag {
		return daemon.DiscordBot{}, &daemon.APIError{StatusCode: http.StatusPreconditionFailed}
	}
	if name, ok := fields["name"].(string); ok {
		s.bot.Name = name
	}
	if owner, ok := fields["owner_id"].(string); ok {
		s.bot.OwnerID = owner
	}
	s.bot.ETag += "+"
	return s.bot, nil
}

// discordEditing is the screen on one bot with its edit form open, saving
// through server.
func discordEditing(server *discordServer) Model {
	m := New(&daemon.Connection{}, "s")
	m.editBot = server.edit
	m, _ = m.Update(discordLoadedMsg{Gen: m.Generation, Mounted: true, Bots: []daemon.DiscordBot{server.bot}})
	m, _ = m.Update(tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})
	return m
}

// typeInto replaces a form field's value as keys would.
func typeInto(m *Model, key, value string) {
	m.Form.Inputs[key].SetValue(value)
}

// run delivers cmd's message, as the program would.
func run(m Model, cmd tea.Cmd) Model {
	if cmd == nil {
		return m
	}
	m, _ = m.Update(cmd())
	return m
}

const (
	ownerA = "80351110224678912"
	ownerB = "80351110224678913"
	ownerC = "80351110224678914"
)

// A draft sends only the fields typed in it. A configuration write elsewhere
// moves an untouched field and the ETag under the draft; one that changed a
// typed field too is refused, and the form then keeps what was typed, names
// the field, and saves again with the newer ETag. Live state alone never
// moves the draft.
func TestDiscordDraftSavesOnlyItsEdits(t *testing.T) {
	property.Check(t, func(rt *rapid.T) {
		base := daemon.DiscordBot{ID: "b1", SessionID: "s", Name: "albedo", OwnerID: ownerA, ETag: `"r1"`, Enabled: true, State: "online"}
		server := &discordServer{bot: base}
		m := discordEditing(server)

		typed := map[string]string{}
		if rapid.Bool().Draw(rt, "edit name") {
			typed[discordFieldName] = rapid.SampledFrom([]string{"scribe", "gardener"}).Draw(rt, "typed name")
		}
		if rapid.Bool().Draw(rt, "edit owner") {
			typed[discordFieldOwner] = rapid.SampledFrom([]string{ownerB, ownerC}).Draw(rt, "typed owner")
		}
		for key, value := range typed {
			typeInto(&m, key, value)
		}

		// Elsewhere: live state, and perhaps a configuration write.
		fresh := server.bot
		fresh.State = rapid.SampledFrom([]string{"connecting", "reconnecting", "failed"}).Draw(rt, "state")
		if rapid.Bool().Draw(rt, "written elsewhere") {
			fresh.ETag = `"r2"`
			fresh.Name = rapid.SampledFrom([]string{"albedo", "scribe", "warden"}).Draw(rt, "name elsewhere")
			fresh.OwnerID = rapid.SampledFrom([]string{ownerA, ownerB}).Draw(rt, "owner elsewhere")
		}
		server.bot = fresh
		m, _ = m.Update(discordLoadedMsg{Gen: m.Generation, Seq: screenstate.NextGeneration(), Quiet: true, Mounted: true, Bots: []daemon.DiscordBot{fresh}})

		was := map[string]string{discordFieldName: base.Name, discordFieldOwner: base.OwnerID}
		now := map[string]string{discordFieldName: fresh.Name, discordFieldOwner: fresh.OwnerID}
		var collided []string
		for _, key := range []string{discordFieldName, discordFieldOwner} {
			if value, ok := typed[key]; ok && value != was[key] && now[key] != was[key] && now[key] != value {
				collided = append(collided, key)
			}
		}
		wantETag := fresh.ETag
		if len(collided) > 0 {
			wantETag = base.ETag
		}
		if m.Form == nil || m.Form.Editing.ETag != wantETag {
			rt.Fatalf("draft after the refresh is on %+v, want ETag %s", m.Form, wantETag)
		}
		for key := range was {
			want, ok := typed[key]
			switch {
			case !ok && len(collided) == 0:
				want = now[key]
			case !ok:
				want = was[key]
			}
			if got := m.Form.Value(key); got != want {
				rt.Fatalf("%s shows %q after the refresh, want %q", key, got, want)
			}
		}

		m, cmd := m.Update(tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl})
		m = run(m, cmd)
		if len(collided) > 0 {
			// Refused: the reload moves this form onto the bot.
			if m.Form == nil || m.Error == "" || len(server.sent) != 1 {
				rt.Fatalf("a refused save closed the form, said nothing, or was not sent: %+v %q", m.Form, m.Error)
			}
			m, _ = m.Update(discordLoadedMsg{Gen: m.Generation, Seq: screenstate.NextGeneration(), Mounted: true, Bots: []daemon.DiscordBot{fresh}})
			if m.Form == nil || m.Form.Editing.ETag != fresh.ETag || !slices.Equal(m.Form.Conflicts, collided) {
				rt.Fatalf("form after the reload = %+v, want it on %s naming %v", m.Form, fresh.ETag, collided)
			}
			for key, value := range typed {
				if m.Form.Value(key) != value {
					rt.Fatalf("the reload replaced the typed %s", key)
				}
			}
			m, cmd = m.Update(tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl})
			m = run(m, cmd)
		}

		// What the last save sent: each typed field that differs from the
		// bot the draft was on, and nothing else.
		on := now
		if len(server.sent) == 0 {
			for key, value := range typed {
				if value != now[key] {
					rt.Fatalf("typed %s = %q was never sent", key, value)
				}
			}
			return
		}
		last := server.sent[len(server.sent)-1]
		want := map[string]any{}
		for key, value := range typed {
			if value != on[key] {
				want[map[string]string{discordFieldName: "name", discordFieldOwner: "owner_id"}[key]] = value
			}
		}
		if !maps.Equal(last, want) {
			rt.Fatalf("the save sent %v, want %v", last, want)
		}
		if got := server.etags[len(server.etags)-1]; got != fresh.ETag {
			rt.Fatalf("the save sent If-Match %s, want %s", got, fresh.ETag)
		}
		if m.Form != nil || m.Error != "" {
			rt.Fatalf("an accepted save left the form open or an error: %q", m.Error)
		}
		// The answer shows at once, before the reload.
		shown, _ := m.bot("b1")
		if shown.ETag != server.bot.ETag {
			rt.Fatalf("the list shows %s after the save, want the answer's %s", shown.ETag, server.bot.ETag)
		}
	})
}

// Regression: a refused save marked the screen, not the form, so a form
// opened after the first was cancelled moved onto a later change to a field
// it edited, and its save replaced that change unseen.
func TestDiscordRefusalStaysWithItsForm(t *testing.T) {
	base := daemon.DiscordBot{ID: "b1", SessionID: "s", Name: "albedo", OwnerID: ownerA, ETag: `"r1"`, Enabled: true}
	server := &discordServer{bot: base}
	m := discordEditing(server)
	typeInto(&m, discordFieldName, "scribe")
	second := base
	second.ETag, second.Name = `"r2"`, "warden"
	server.bot = second

	m, cmd := m.Update(tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl})
	m = run(m, cmd)
	m, _ = m.Update(tea.KeyPressMsg{Code: tea.KeyEscape})
	m, _ = m.Update(discordLoadedMsg{Gen: m.Generation, Seq: screenstate.NextGeneration(), Mounted: true, Bots: []daemon.DiscordBot{second}})
	m, _ = m.Update(tea.KeyPressMsg{Code: 'e', Mod: tea.ModCtrl})
	typeInto(&m, discordFieldName, "keeper")

	third := second
	third.ETag, third.Name = `"r3"`, "gardener"
	m, _ = m.Update(discordLoadedMsg{Gen: m.Generation, Seq: screenstate.NextGeneration(), Quiet: true, Mounted: true, Bots: []daemon.DiscordBot{third}})
	if m.Form == nil || m.Form.Editing.ETag != second.ETag {
		t.Fatalf("the second form moved onto a change to its own field: %+v", m.Form)
	}
}

// A background load that started before a newer one, or before a saved bot
// was shown, never replaces it.
func TestDiscordDropsAnOlderLoad(t *testing.T) {
	older := daemon.DiscordBot{ID: "b1", SessionID: "s", Name: "albedo", OwnerID: ownerA, ETag: `"r1"`, State: "connecting"}
	newer := older
	newer.ETag, newer.State = `"r2"`, "online"
	m := New(nil, "s")
	m, _ = m.Update(discordLoadedMsg{Gen: m.Generation, Mounted: true, Bots: []daemon.DiscordBot{older}})

	first := m.loadCmd(m.Generation, true)().(discordLoadedMsg)
	second := m.loadCmd(m.Generation, true)().(discordLoadedMsg)
	first.Err, first.Bots = nil, []daemon.DiscordBot{older}
	second.Err, second.Bots = nil, []daemon.DiscordBot{newer}
	m, _ = m.Update(second)
	m, _ = m.Update(first)
	if shown, _ := m.bot("b1"); shown.ETag != newer.ETag {
		t.Fatalf("an older load replaced a newer one: %+v", shown)
	}

	pending := m.loadCmd(m.Generation, true)().(discordLoadedMsg)
	pending.Err, pending.Bots = nil, []daemon.DiscordBot{newer}
	saved := newer
	saved.ETag, saved.Enabled = `"r3"`, true
	m.apply(saved)
	m, _ = m.Update(pending)
	if shown, _ := m.bot("b1"); shown.ETag != saved.ETag {
		t.Fatalf("a load started before the save replaced its answer: %+v", shown)
	}
}

// The gallery's conflict states are the real flows: the list toggles with
// ctrl+t and shows the refusal, and the form keeps its draft, names the
// collision, and saves again with the reloaded ETag.
func TestDiscordGalleryConflicts(t *testing.T) {
	m, server := discordConflictList(120, 40)
	if !slices.EqualFunc(server.sent, []map[string]any{{"enabled": false}}, maps.Equal) || server.etags[0] != galleryBots[0].ETag {
		t.Fatalf("ctrl+t sent %v with %v, want one toggle with the listed ETag", server.sent, server.etags)
	}
	if m.Error == "" || m.Form != nil || m.Loading {
		t.Fatalf("after the refused toggle and reload: error %q, form %v, loading %v", m.Error, m.Form, m.Loading)
	}
	if shown, _ := m.bot("b1"); shown.ETag != server.bot.ETag {
		t.Fatalf("the list shows %s after the reload, want %s", shown.ETag, server.bot.ETag)
	}

	m, server = discordConflictForm(120, 40)
	if m.Form == nil || m.Form.Value(discordFieldName) != "albedo-2" || !slices.Equal(m.Form.Conflicts, []string{discordFieldName}) || m.Error == "" {
		t.Fatalf("the refused form = %+v with error %q, want the draft kept and its name named", m.Form, m.Error)
	}
	m, cmd := m.Update(tea.KeyPressMsg{Code: 's', Mod: tea.ModCtrl})
	m = run(m, cmd)
	if got := server.etags[len(server.etags)-1]; got != discordElsewhere().ETag {
		t.Fatalf("the second save sent If-Match %s, want the reloaded %s", got, discordElsewhere().ETag)
	}
	if last := server.sent[len(server.sent)-1]; !maps.Equal(last, map[string]any{"name": "albedo-2"}) || m.Form != nil {
		t.Fatalf("the second save sent %v and left form %v", last, m.Form)
	}
}
