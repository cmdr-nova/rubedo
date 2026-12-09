package daemon

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"albedo/cli/internal/daemon/protocol"
)

type (
	CachePolicyPage  = protocol.CachePolicyPage
	CachePolicyQuery struct {
		Extension, Host, Model, Next string
		Limit                        int
	}
)

type (
	RequestRecordPage = protocol.RequestRecordPage
	QuotaPage         = protocol.QuotaPage
	QuotaObservation  = protocol.QuotaObservation
)

func GetCachePolicy(ctx context.Context, conn *Connection, query CachePolicyQuery) (CachePolicyPage, error) {
	params := protocol.ListModelsParams{View: new("cache-policy"), Limit: new(int64(min(200, max(1, query.Limit))))}
	if query.Extension != "" {
		params.Extension = &query.Extension
	}
	if query.Host != "" {
		params.Host = &query.Host
	}
	if query.Model != "" {
		params.Model = &query.Model
	}
	if query.Next != "" {
		params.Next = &query.Next
	}
	var result protocol.CachePolicyPage
	err := executeRead(ctx, conn, operation{Name: "inspect cache policy", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewListModelsRequest(base, &params)
	}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &result) })
	return result, err
}

func GetRequestRecords(ctx context.Context, conn *Connection, session, next string, limit int) (RequestRecordPage, error) {
	params := protocol.GetSessionRequestsParams{Limit: new(int64(min(200, max(1, limit))))}
	if next != "" {
		params.Next = &next
	}
	var result protocol.RequestRecordPage
	err := executeRead(ctx, conn, operation{Capability: "context", Name: "inspect provider requests", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetSessionRequestsRequest(base, session, &params)
	}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &result) })
	return result, err
}

// GetLatestQuota is the newest reading of every limit of every account.
func GetLatestQuota(ctx context.Context, conn *Connection) ([]QuotaObservation, error) {
	var result protocol.Server
	err := executeRead(ctx, conn, operation{Name: "read latest quota", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
		return protocol.NewGetServerRequest(base, nil)
	}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &result) })
	return result.Quota, err
}

// QuotaTrailQuery names one limit of one account, and optionally how far back to read.
type QuotaTrailQuery struct {
	Provider string
	Account  string
	Limit    string
	Since    time.Time
}

// GetQuotaTrail is a limit's readings, oldest first. It reads at most five
// pages of 200, newest first, so a limit with more than that since the bound
// comes back without its oldest readings: a trail is for drawing, not for audit.
func GetQuotaTrail(ctx context.Context, conn *Connection, q QuotaTrailQuery) ([]QuotaObservation, error) {
	observations := []QuotaObservation{}
	next := ""
	seen := map[string]bool{}
	for range 5 {
		params := protocol.GetServerParams{
			Include:       new("quota_history"),
			Limit:         new(int64(200)),
			QuotaProvider: &q.Provider,
			QuotaAccount:  &q.Account,
			QuotaLimit:    &q.Limit,
		}
		if !q.Since.IsZero() {
			formatted := q.Since.UTC().Format(time.RFC3339Nano)
			params.QuotaSince = &formatted
		}
		if next != "" {
			params.Next = &next
		}
		var result protocol.Server
		err := executeRead(ctx, conn, operation{Name: "inspect quota trail", BuildRequest: func(base string, body io.Reader) (*http.Request, error) {
			return protocol.NewGetServerRequest(base, &params)
		}, Policy: readRecovery}, func(data []byte) error { return decodeRequired(data, &result, "quota_history") })
		if err != nil {
			return nil, err
		}
		if result.QuotaHistory == nil {
			return nil, fieldError("quota history")
		}
		observations = append(observations, result.QuotaHistory.Items...)
		next = value(result.QuotaHistory.Next)
		if next == "" {
			break
		}
		if seen[next] {
			return nil, fieldError("quota trail page cursor")
		}
		seen[next] = true
	}
	slices.Reverse(observations)
	return observations, nil
}

// Platform inspectors are rendered locally from typed facts. Their domain APIs
// remain usable by clients that do not display terminal pages.
func loadPlatformInspector(ctx context.Context, conn *Connection, snapshot Session, command string) (*PageDocument, error) {
	doc := &PageDocument{Title: strings.TrimPrefix(command, "/"), Rows: []PageRow{}, Actions: []PageAction{}, Session: &snapshot}
	var err error
	switch command {
	case "/ttl":
		err = loadCachePolicyInspector(ctx, conn, doc)
	case "/requests":
		err = loadRequestRecordsInspector(ctx, conn, snapshot, doc)
	default:
		return nil, fmt.Errorf("unknown platform inspector %s", command)
	}
	if err != nil {
		return nil, err
	}
	doc.Summary = strings.TrimSpace(doc.Summary)
	doc.Empty = "No observations yet."
	return doc, nil
}

func loadCachePolicyInspector(ctx context.Context, conn *Connection, doc *PageDocument) error {
	next := ""
	seen := map[string]bool{}
	for {
		page, err := GetCachePolicy(ctx, conn, CachePolicyQuery{Limit: 200, Next: next})
		if err != nil {
			return err
		}
		if next == "" {
			doc.Summary += formatCachePolicyLayers(page.Layers)
		}
		for _, entry := range page.Entries {
			if err := appendInspectorRow(doc, entry.ID, entry.ID, entry.Policy, entry); err != nil {
				return err
			}
		}
		next = value(page.Next)
		if next == "" {
			return nil
		}
		if seen[next] {
			return fieldError("inspector page cursor")
		}
		seen[next] = true
	}
}

func formatCachePolicyLayers(layers []protocol.CachePolicyLayer) string {
	var summary strings.Builder
	for _, layer := range layers {
		state := "loaded"
		if !layer.Loaded {
			state = "not loaded"
		}
		if layer.Error != nil {
			state = layer.Error.Detail
		}
		fmt.Fprintf(&summary, "%s: %s · %s\n", layer.Name, state, layer.Path)
	}
	return summary.String()
}

func loadRequestRecordsInspector(ctx context.Context, conn *Connection, snapshot Session, doc *PageDocument) error {
	next := ""
	seen := map[string]bool{}
	var calls int
	for {
		page, err := GetRequestRecords(ctx, conn, snapshot.ID, next, 200)
		if err != nil {
			return err
		}
		for _, entry := range page.Items {
			calls++
			if err := appendInspectorRow(doc, strconv.FormatInt(entry.Sequence, 10), entry.ProviderProfile+" · "+entry.Model, entry.Outcome, entry); err != nil {
				return err
			}
		}
		doc.Summary = formatRequestRecordsSummary(calls, snapshot.wire.Usage.Spent)
		next = value(page.Next)
		if next == "" {
			return nil
		}
		if seen[next] {
			return fieldError("inspector page cursor")
		}
		seen[next] = true
	}
}

func formatRequestRecordsSummary(calls int, spent *protocol.Cost) string {
	summary := fmt.Sprintf("%d calls", calls)
	if spent != nil {
		summary += " · spent " + spent.Basis + " " + FormatCharge(spent.Usd)
	}
	return summary
}

func appendInspectorRow(doc *PageDocument, id, text, badge string, details any) error {
	encoded, err := json.MarshalIndent(details, "", "  ")
	if err != nil {
		return err
	}
	doc.Rows = append(doc.Rows, PageRow{ID: id, Text: text, Badge: badge, Detail: string(encoded), Tone: TonePlain})
	return nil
}
