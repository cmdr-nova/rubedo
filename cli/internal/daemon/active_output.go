package daemon

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net/url"
	"os"
	"strings"
	"unicode/utf8"

	"albedo/cli/internal/daemon/protocol"
)

func validateActiveOutput(session string, outputs []protocol.ActiveOutput) error {
	if outputs == nil || len(outputs) > 256 {
		return fieldError("active output")
	}
	seen := map[string]bool{}
	var total int64
	inlineBytes := 0
	for _, output := range outputs {
		if err := validateActiveOutputDescriptor(output, seen); err != nil {
			return err
		}
		seen[output.MessageID] = true
		total += output.Bytes
		if output.Bytes > 64*1024*1024 || total > 64*1024*1024 {
			return fieldError("active output size")
		}
		if output.Text != nil {
			inlineBytes += inlineOutputSize(*output.Text)
			if inlineBytes > 64*1024 {
				return fieldError("active output inline size")
			}
			if !utf8.ValidString(*output.Text) || int64(len(*output.Text)) != output.Bytes {
				return fieldError("active output text")
			}
			continue
		}
		if err := validateActiveOutputReference(session, output); err != nil {
			return err
		}
	}
	return nil
}

func validateActiveOutputDescriptor(output protocol.ActiveOutput, seen map[string]bool) error {
	if output.MessageID == "" || output.RunID == "" || seen[output.MessageID] || output.Bytes < 0 {
		return fieldError("active output descriptor")
	}
	if output.Kind != "text" && output.Kind != "thinking" {
		return fieldError("active output descriptor")
	}
	if (output.Text == nil) == (output.Reference == nil) {
		return fieldError("active output descriptor")
	}
	if output.ElapsedMs != nil && *output.ElapsedMs < 0 {
		return fieldError("active output descriptor")
	}
	return nil
}

func validateActiveOutputReference(session string, output protocol.ActiveOutput) error {
	reference := output.Reference
	parsed, err := url.Parse(reference.URL)
	prefix := "/sessions/" + url.PathEscape(session) + "/active-output/"
	if err != nil || parsed.IsAbs() || parsed.Host != "" || parsed.Fragment != "" {
		return fieldError("active output reference")
	}
	if !strings.HasPrefix(parsed.Path, prefix) {
		return fieldError("active output reference")
	}
	suffix := strings.TrimPrefix(parsed.Path, prefix)
	if suffix == "" || strings.Contains(suffix, "/") || parsed.Query().Get("snapshot") == "" {
		return fieldError("active output reference")
	}
	if reference.Field != output.Kind || reference.Bytes != output.Bytes {
		return fieldError("active output reference")
	}
	return nil
}

// The daemon budgets the UTF-8 contents of JSON strings, including JSON
// escapes but excluding delimiters. It does not HTML-escape markup.
func inlineOutputSize(text string) int {
	size := len(text)
	for i := range len(text) {
		switch text[i] {
		case '"', '\\', '\b', '\f', '\n', '\r', '\t':
			size++
		default:
			if text[i] < 0x20 {
				size += 5
			}
		}
	}
	return size
}

type stagedActiveOutput struct {
	output protocol.ActiveOutput
	offset int64
}
type activeOutputStage struct {
	file    *os.File
	outputs []stagedActiveOutput
}

func (stage *activeOutputStage) close() {
	if stage != nil && stage.file != nil {
		name := stage.file.Name()
		_ = stage.file.Close()
		_ = os.Remove(name)
	}
}

// Validate and stage complete prefixes before replacing any visible state. Large
// prefixes stay on disk rather than accumulating in the pending event batch.
func stageActiveOutput(ctx context.Context, conn *Connection, outputs []protocol.ActiveOutput) (*activeOutputStage, error) {
	stage := &activeOutputStage{}
	if len(outputs) == 0 {
		return stage, nil
	}
	offset := int64(0)
	for _, output := range outputs {
		stage.outputs = append(stage.outputs, stagedActiveOutput{output: output, offset: offset})
		if output.Reference == nil {
			continue
		}
		if stage.file == nil {
			file, err := os.CreateTemp("", "albedo-active-output-*")
			if err != nil {
				return nil, err
			}
			stage.file = file
		}
		if err := stage.readReference(ctx, conn, output); err != nil {
			stage.close()
			return nil, err
		}
		offset += output.Bytes
	}
	return stage, nil
}

func (stage *activeOutputStage) readReference(ctx context.Context, conn *Connection, output protocol.ActiveOutput) error {
	route, _ := url.Parse(output.Reference.URL)
	reader := &activeOutputReferenceReader{
		stage:     stage,
		contentID: route.Path[strings.LastIndex(route.Path, "/")+1:],
		output:    output,
	}
	return walkPages(func(next *string) (protocol.EntryContentPage, *string, error) {
		return fetchActiveOutputPage(ctx, conn, route, next)
	}, reader.consumePage, "repeated active output page")
}

func fetchActiveOutputPage(ctx context.Context, conn *Connection, route *url.URL, next *string) (protocol.EntryContentPage, *string, error) {
	query := route.Query()
	if next != nil {
		query.Set("next", *next)
	}
	route.RawQuery = query.Encode()
	var page protocol.EntryContentPage
	err := executeRead(ctx, conn, operation{Name: "read active output", Path: route.String(), Policy: readRecovery}, func(data []byte) error {
		return decodeRequired(data, &page)
	})
	return page, page.Next, err
}

type activeOutputReferenceReader struct {
	stage     *activeOutputStage
	contentID string
	output    protocol.ActiveOutput
	offset    int64
	complete  bool
}

func (reader *activeOutputReferenceReader) consumePage(page protocol.EntryContentPage) error {
	if page.EntryID != reader.contentID || len(page.Parts) == 0 || reader.complete {
		return fieldError("active output content identity")
	}
	for _, part := range page.Parts {
		if err := reader.consumePart(part); err != nil {
			return err
		}
	}
	if page.Next == nil && (!reader.complete || reader.offset != reader.output.Bytes) {
		return fieldError("active output content completeness")
	}
	if page.Next != nil && reader.complete {
		return fieldError("active output content completeness")
	}
	return nil
}

func (reader *activeOutputReferenceReader) consumePart(part protocol.ContentPart) error {
	invalidPart := part.Field != reader.output.Kind ||
		part.Encoding != "utf8" ||
		part.OffsetBytes != reader.offset ||
		!utf8.ValidString(part.Text) ||
		reader.complete ||
		(part.Text == "" && !part.Complete)
	if invalidPart {
		return fieldError("active output content offset")
	}
	reader.offset += int64(len(part.Text))
	if reader.offset > reader.output.Bytes {
		return fieldError("active output content cutoff")
	}
	if _, err := io.WriteString(reader.stage.file, part.Text); err != nil {
		return err
	}
	reader.complete = part.Complete
	return nil
}

func (stage *activeOutputStage) deliver(ctx context.Context, onEvent func(StreamEvent) error) error {
	if stage == nil {
		return nil
	}
	for _, item := range stage.outputs {
		if err := stage.deliverItem(ctx, item, onEvent); err != nil {
			return err
		}
	}
	return nil
}

func (stage *activeOutputStage) deliverItem(ctx context.Context, item stagedActiveOutput, onEvent func(StreamEvent) error) error {
	reader := bufio.NewReader(stage.openItemReader(item))
	var chunk strings.Builder
	for {
		char, size, done, err := readActiveOutputRune(ctx, reader)
		if err != nil {
			return err
		}
		if done {
			break
		}
		if chunk.Len()+size > 64*1024 {
			if err := emitActiveOutputChunk(item.output, &chunk, false, onEvent); err != nil {
				return err
			}
		}
		chunk.WriteRune(char)
	}
	return emitActiveOutputChunk(item.output, &chunk, true, onEvent)
}

func (stage *activeOutputStage) openItemReader(item stagedActiveOutput) io.Reader {
	if item.output.Text != nil {
		return strings.NewReader(*item.output.Text)
	}
	return io.NewSectionReader(stage.file, item.offset, item.output.Bytes)
}

func readActiveOutputRune(ctx context.Context, reader *bufio.Reader) (rune, int, bool, error) {
	if err := ctx.Err(); err != nil {
		return 0, 0, false, err
	}
	char, size, err := reader.ReadRune()
	if errors.Is(err, io.EOF) {
		return 0, 0, true, nil
	}
	if err != nil {
		return 0, 0, false, err
	}
	if char == utf8.RuneError && size == 1 {
		return 0, 0, false, fieldError("active output UTF-8")
	}
	return char, size, false, nil
}

func emitActiveOutputChunk(output protocol.ActiveOutput, chunk *strings.Builder, final bool, onEvent func(StreamEvent) error) error {
	event := StreamEvent{
		Type:           EventType(output.Kind),
		Text:           chunk.String(),
		MessageID:      output.MessageID,
		TurnID:         output.RunID,
		SnapshotOrigin: true,
	}
	if final && output.ElapsedMs != nil {
		event.ElapsedMs = *output.ElapsedMs
		event.ElapsedObserved = true
	}
	if err := onEvent(event); err != nil {
		return err
	}
	chunk.Reset()
	return nil
}
