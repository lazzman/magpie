package gateway

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/yetone/magpie/internal/provider"
	"github.com/yetone/magpie/internal/usage"
)

// slowStart streams the role chunk at once and its text only after wait,
// or never when the request goes first.
type slowStart struct {
	wait      time.Duration
	slowCount int32
	n         atomic.Int32
}

func (s *slowStart) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	io.ReadAll(r.Body)
	attempt := s.n.Add(1)
	w.Header().Set("Content-Type", "text/event-stream")
	w.WriteHeader(200)
	io.WriteString(w, `data: {"id":"s","choices":[{"index":0,"delta":{"role":"assistant"}}]}`+"\n\n")
	w.(http.Flusher).Flush()
	if s.slowCount == 0 || attempt <= s.slowCount {
		select {
		case <-r.Context().Done():
			return
		case <-time.After(s.wait):
		}
	}
	io.WriteString(w, `data: {"id":"s","choices":[{"index":0,"delta":{"content":"slow answer"},"finish_reason":"stop"}]}`+"\n\n"+"data: [DONE]\n\n")
}

const chatStreamOK = `data: {"id":"b","choices":[{"index":0,"delta":{"role":"assistant","content":"from b"},"finish_reason":"stop"}]}` + "\n\n" + "data: [DONE]\n\n"

func slowOn(t *testing.T, id string, h http.Handler) {
	t.Helper()
	up := httptest.NewServer(h)
	t.Cleanup(up.Close)
	if err := provider.Save(provider.Provider{ID: id, Name: strings.ToUpper(id), Key: "k", Models: []string{"m"}, Chat: up.URL + "/v1"}); err != nil {
		t.Fatal(err)
	}
}

// A member that hasn't begun its answer within the group's first-token
// time is let go before any of it reaches the agent, and the next one
// answers; the slow one doesn't rest. The last one is always waited for.
func TestGroupFirstTokenFailsOver(t *testing.T) {
	fresh(t)
	a := &slowStart{wait: 10 * time.Second}
	b := &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
	slowOn(t, "a", a)
	scriptedOn(t, "b", provider.Chat, b)
	if err := provider.SaveGroup(provider.Group{Name: "G", Members: []string{"a/m", "b/m"}, Routing: provider.Ordered, FirstToken: 1}); err != nil {
		t.Fatal(err)
	}
	s := New()
	began := time.Now()
	code, body := postAs(t, s, "", `{"model":"group/g","stream":true,"messages":[{"role":"user","content":"hi"}]}`)
	if took := time.Since(began); took > 5*time.Second {
		t.Fatalf("took %s", took)
	}
	if code != 200 || !strings.Contains(body, "from b") || strings.Contains(body, "slow answer") || a.n.Load() != 1 || b.n != 1 {
		t.Fatalf("%d %s (a %d, b %d)", code, body, a.n.Load(), b.n)
	}
	r := s.trace.routes[len(s.trace.routes)-1]
	if len(r.Tries) != 2 || r.Tries[0].Fail != failSlow || r.Tries[0].Rest != nil || r.Tries[1].Status != 200 {
		t.Fatalf("tries: %+v", r.Tries)
	}
	recs := usage.Load(time.Time{})
	if len(recs) == 0 {
		t.Fatal("no record")
	}
	last := recs[len(recs)-1]
	if last.Sent <= 0 || last.TTFT <= 0 || last.Sent > last.TTFT {
		t.Fatalf("sent %d, ttft %d", last.Sent, last.TTFT)
	}

	// a lone member keeps retrying at FirstToken until an attempt answers
	fresh(t)
	a = &slowStart{wait: 2 * time.Second, slowCount: 2}
	slowOn(t, "a", a)
	provider.SaveGroup(provider.Group{Name: "G", Members: []string{"a/m"}, Routing: provider.Ordered, FirstToken: 1})
	s = New()
	if code, body := postAs(t, s, "", `{"model":"group/g","stream":true,"messages":[{"role":"user","content":"hi"}]}`); code != 200 || !strings.Contains(body, "slow answer") || a.n.Load() != 3 {
		t.Fatalf("last: %d %s (a %d)", code, body, a.n.Load())
	}

	// a member that answers in time is kept
	fresh(t)
	a = &slowStart{wait: 100 * time.Millisecond}
	b = &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
	slowOn(t, "a", a)
	scriptedOn(t, "b", provider.Chat, b)
	provider.SaveGroup(provider.Group{Name: "G", Members: []string{"a/m", "b/m"}, Routing: provider.Ordered, FirstToken: 1})
	s = New()
	if code, body := postAs(t, s, "", `{"model":"group/g","stream":true,"messages":[{"role":"user","content":"hi"}]}`); code != 200 || !strings.Contains(body, "slow answer") || b.n != 0 {
		t.Fatalf("in time: %d %s (b %d)", code, body, b.n)
	}
}

func TestGroupFirstVisibleTextWaitsPastReasoning(t *testing.T) {
	fresh(t)
	reasoning := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		event, _ := json.Marshal(map[string]any{"id": "a", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"reasoning_content": "thinking"}}}})
		io.WriteString(w, "data: "+string(event)+"\n\n")
		w.(http.Flusher).Flush()
		select {
		case <-r.Context().Done():
			return
		case <-time.After(3 * time.Second):
		}
		event, _ = json.Marshal(map[string]any{"id": "a", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"content": "slow answer"}, "finish_reason": "stop"}}})
		io.WriteString(w, "data: "+string(event)+"\n\ndata: [DONE]\n\n")
	}))
	t.Cleanup(reasoning.Close)
	if err := provider.Save(provider.Provider{ID: "a", Name: "A", Key: "ka", Models: []string{"m"}, Chat: reasoning.URL + "/v1"}); err != nil {
		t.Fatal(err)
	}
	backup := &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
	scriptedOn(t, "b", provider.Chat, backup)
	if err := provider.SaveGroup(provider.Group{Name: "G", Members: []string{"a/m", "b/m"}, Routing: provider.Ordered, FirstToken: 1, FirstTokenMode: provider.FirstTokenText}); err != nil {
		t.Fatal(err)
	}
	s := New()
	started := time.Now()
	code, body := postAs(t, s, "", "{\"model\":\"group/g\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}")
	if took := time.Since(started); took > 5*time.Second {
		t.Fatalf("took %s; the reasoning-only try should be cut after 1s", took)
	}
	if code != http.StatusOK || !strings.Contains(body, "from b") || strings.Contains(body, "thinking") || strings.Contains(body, "slow answer") || backup.n != 1 {
		t.Fatalf("%d %s (backup asked %d times)", code, body, backup.n)
	}
	tries := lastRoute(s).Tries
	if len(tries) != 2 || tries[0].Fail != failSlow || !strings.Contains(tries[0].Error, "visible text or a tool call") || tries[1].Status != http.StatusOK {
		t.Fatalf("tries %+v", tries)
	}
}

func TestGroupFirstVisibleTextKeepsAVisibleStart(t *testing.T) {
	fresh(t)
	first := &slowStart{wait: 100 * time.Millisecond}
	backup := &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
	slowOn(t, "a", first)
	scriptedOn(t, "b", provider.Chat, backup)
	if err := provider.SaveGroup(provider.Group{Name: "G", Members: []string{"a/m", "b/m"}, Routing: provider.Ordered, FirstToken: 1, FirstTokenMode: provider.FirstTokenText}); err != nil {
		t.Fatal(err)
	}
	s := New()
	code, body := postAs(t, s, "", "{\"model\":\"group/g\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}")
	if code != http.StatusOK || !strings.Contains(body, "slow answer") || backup.n != 0 {
		t.Fatalf("%d %s (backup asked %d times)", code, body, backup.n)
	}
}

func TestGroupFirstVisibleTextAcceptsToolCall(t *testing.T) {
	fresh(t)
	toolEvent, _ := json.Marshal(map[string]any{"id": "a", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"tool_calls": []any{map[string]any{"index": 0, "id": "call_1", "type": "function", "function": map[string]any{"name": "lookup", "arguments": "{}"}}}}, "finish_reason": "tool_calls"}}})
	tool := &scripted{replies: []reply{{200, "text/event-stream", "data: " + string(toolEvent) + "\n\ndata: [DONE]\n\n"}}}
	scriptedOn(t, "a", provider.Chat, tool)
	backup := &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
	scriptedOn(t, "b", provider.Chat, backup)
	if err := provider.SaveGroup(provider.Group{Name: "G", Members: []string{"a/m", "b/m"}, Routing: provider.Ordered, FirstToken: 1, FirstTokenMode: provider.FirstTokenText}); err != nil {
		t.Fatal(err)
	}
	s := New()
	code, body := postAs(t, s, "", "{\"model\":\"group/g\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}")
	if code != http.StatusOK || !strings.Contains(body, "lookup") || backup.n != 0 {
		t.Fatalf("%d %s (backup asked %d times)", code, body, backup.n)
	}
	tries := lastRoute(s).Tries
	if len(tries) != 1 || tries[0].Status != http.StatusOK {
		t.Fatalf("tries %+v", tries)
	}
}

func TestVisibleTextEventAcrossProtocols(t *testing.T) {
	encode := func(value any) []byte {
		body, err := json.Marshal(value)
		if err != nil {
			t.Fatal(err)
		}
		return append(append([]byte("data: "), body...), []byte("\n\n")...)
	}
	cases := []struct {
		name  string
		event any
		want  bool
	}{
		{"chat blank", map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": "  \n"}}}}, false},
		{"chat reasoning", map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"reasoning_content": "thinking"}}}}, false},
		{"chat text", map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"content": "answer"}}}}, true},
		{"responses text", map[string]any{"type": "response.output_text.delta", "delta": "answer"}, true},
		{"anthropic text", map[string]any{"type": "content_block_delta", "delta": map[string]any{"type": "text_delta", "text": "answer"}}, true},
		{"gemini thought", map[string]any{"candidates": []any{map[string]any{"content": map[string]any{"parts": []any{map[string]any{"text": "thinking", "thought": true}}}}}}, false},
		{"gemini text with event name", map[string]any{"candidates": []any{map[string]any{"content": map[string]any{"parts": []any{map[string]any{"text": "answer"}}}}}}, true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := visibleTextEvent(encode(c.event)); got != c.want {
				t.Fatalf("visibleTextEvent = %v, want %v", got, c.want)
			}
		})
	}
	toolEvent := encode(map[string]any{"candidates": []any{map[string]any{"content": map[string]any{"parts": []any{map[string]any{"functionCall": map[string]any{"name": "lookup", "args": map[string]any{}}}}}}}})
	if !firstVisibleToolCall(toolEvent) {
		t.Fatal("Gemini function call did not count as a visible start")
	}
}

// A group in a group times its own members' first tokens (#2246): the
// innermost group that sets a FirstToken is the one that counts, and the
// group asked for only times those under no group that sets one.
func TestNestedGroupFirstToken(t *testing.T) {
	for _, c := range []struct {
		name         string
		outer, inner int
	}{
		{"inner only", 0, 1},
		{"inner under a longer outer", 60, 1},
		{"outer only", 1, 0},
	} {
		t.Run(c.name, func(t *testing.T) {
			fresh(t)
			a := &slowStart{wait: 10 * time.Second}
			b := &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
			slowOn(t, "a", a)
			scriptedOn(t, "b", provider.Chat, b)
			if err := provider.SaveGroup(provider.Group{Name: "In", Members: []string{"a/m", "b/m"}, Routing: provider.Ordered, FirstToken: c.inner}); err != nil {
				t.Fatal(err)
			}
			if err := provider.SaveGroup(provider.Group{Name: "G", Members: []string{"group/in"}, Routing: provider.Ordered, FirstToken: c.outer}); err != nil {
				t.Fatal(err)
			}
			s := New()
			began := time.Now()
			code, body := postAs(t, s, "", `{"model":"group/g","stream":true,"messages":[{"role":"user","content":"hi"}]}`)
			if took := time.Since(began); took > 5*time.Second {
				t.Fatalf("took %s", took)
			}
			if code != 200 || !strings.Contains(body, "from b") || a.n.Load() != 1 || b.n != 1 {
				t.Fatalf("%d %s (a %d, b %d)", code, body, a.n.Load(), b.n)
			}
			r := s.trace.routes[len(s.trace.routes)-1]
			if len(r.Tries) != 2 || r.Tries[0].Fail != failSlow || !strings.HasSuffix(r.Tries[0].Error, "no first token in 1s") {
				t.Fatalf("tries: %+v", r.Tries)
			}
		})
	}
}

// A rule of a group in the group picks the model without taking the group's
// first token's wait off it (Pluviophile on Discord, after #2246): the rule
// goes over the group's members as that group has them, the groups above it
// cut off, and the wait it was reached through went with them, so a hanging
// member was waited out for the vendor's own five minutes. A model the rule
// takes from another group leaves that group's wait behind, as before.
func TestNestedRuleKeepsFirstToken(t *testing.T) {
	always := func(use string) []provider.Rule { return []provider.Rule{{Use: use, Tokens: 1}} }
	models := []string{"a/m", "b/m"}
	for _, c := range []struct {
		name   string
		groups []provider.Group // the last is the one asked for
		waited bool             // a's slow answer is waited for
	}{
		{"the ruled group's own", []provider.Group{
			{ID: "in", Members: models, Rules: always("a/m"), FirstToken: 1},
			{ID: "g", Members: []string{"group/in"}},
		}, false},
		{"two groups down", []provider.Group{
			{ID: "in", Members: models, Rules: always("a/m"), FirstToken: 1},
			{ID: "mid", Members: []string{"group/in"}},
			{ID: "g", Members: []string{"group/mid"}},
		}, false},
		{"the group between", []provider.Group{
			{ID: "in", Members: models, Rules: always("a/m")},
			{ID: "mid", Members: []string{"group/in"}, FirstToken: 1},
			{ID: "g", Members: []string{"group/mid"}},
		}, false},
		{"under a longer one asked for", []provider.Group{
			{ID: "in", Members: models, Rules: always("a/m"), FirstToken: 1},
			{ID: "g", Members: []string{"group/in"}, FirstToken: 60},
		}, false},
		{"a rule in each", []provider.Group{
			{ID: "in", Members: models, Rules: always("a/m"), FirstToken: 1},
			{ID: "mid", Members: []string{"group/in"}, Rules: always("group/in")},
			{ID: "g", Members: []string{"group/mid"}, Rules: always("group/mid")},
		}, false},
		{"taken from a group with one", []provider.Group{
			{ID: "first", Members: models, FirstToken: 1},
			{ID: "review", Members: models},
			{ID: "mid", Members: []string{"group/first", "group/review"}, Rules: always("group/review")},
			{ID: "g", Members: []string{"group/mid"}},
		}, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			fresh(t)
			a := &slowStart{wait: 10 * time.Second}
			if c.waited {
				a.wait = 2500 * time.Millisecond
			}
			b := &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
			slowOn(t, "a", a)
			scriptedOn(t, "b", provider.Chat, b)
			for _, g := range c.groups {
				g.Name, g.Routing = g.ID, provider.Ordered
				if err := provider.SaveGroup(g); err != nil {
					t.Fatal(err)
				}
			}
			s := New()
			code, body := postAs(t, s, "", `{"model":"group/g","stream":true,"messages":[{"role":"user","content":"review this code"}]}`)
			r := lastRoute(s)
			if len(r.Nested) == 0 || r.Nested[len(r.Nested)-1].Rule == nil {
				t.Fatalf("no nested rule hit: %+v", r)
			}
			if c.waited {
				if code != 200 || !strings.Contains(body, "slow answer") || b.n != 0 {
					t.Fatalf("not waited for: %d %s (b %d) %+v", code, body, b.n, r.Tries)
				}
				return
			}
			if code != 200 || !strings.Contains(body, "from b") || a.n.Load() != 1 || b.n != 1 {
				t.Fatalf("%d %s (a %d, b %d) %+v", code, body, a.n.Load(), b.n, r.Tries)
			}
			if len(r.Tries) != 2 || r.Tries[0].Fail != failSlow || !strings.HasSuffix(r.Tries[0].Error, "no first token in 1s") {
				t.Fatalf("tries: %+v", r.Tries)
			}
		})
	}
}

// A nested group's rule keeps the group's slow-start mode too: a
// reasoning-only start is let go at the inner group's FirstToken and the
// next member answers, rather than the default "any content" rule waiting
// for the reasoning to turn into text.
func TestNestedRuleKeepsFirstTokenMode(t *testing.T) {
	fresh(t)
	reasoning := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		event, _ := json.Marshal(map[string]any{"id": "a", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"reasoning_content": "thinking"}}}})
		io.WriteString(w, "data: "+string(event)+"\n\n")
		w.(http.Flusher).Flush()
		select {
		case <-r.Context().Done():
			return
		case <-time.After(3 * time.Second):
		}
		event, _ = json.Marshal(map[string]any{"id": "a", "choices": []any{map[string]any{"index": 0, "delta": map[string]any{"content": "slow answer"}, "finish_reason": "stop"}}})
		io.WriteString(w, "data: "+string(event)+"\n\ndata: [DONE]\n\n")
	}))
	t.Cleanup(reasoning.Close)
	if err := provider.Save(provider.Provider{ID: "a", Name: "A", Key: "ka", Models: []string{"m"}, Chat: reasoning.URL + "/v1"}); err != nil {
		t.Fatal(err)
	}
	backup := &scripted{replies: []reply{{200, "text/event-stream", chatStreamOK}}}
	scriptedOn(t, "b", provider.Chat, backup)
	if err := provider.SaveGroup(provider.Group{
		ID: "in", Name: "In", Members: []string{"a/m", "b/m"}, Routing: provider.Ordered,
		FirstToken: 1, FirstTokenMode: provider.FirstTokenText,
		Rules: []provider.Rule{{Use: "a/m", Tokens: 1}},
	}); err != nil {
		t.Fatal(err)
	}
	if err := provider.SaveGroup(provider.Group{ID: "g", Name: "G", Members: []string{"group/in"}, Routing: provider.Ordered}); err != nil {
		t.Fatal(err)
	}
	s := New()
	began := time.Now()
	code, body := postAs(t, s, "", `{"model":"group/g","stream":true,"messages":[{"role":"user","content":"review this code"}]}`)
	if took := time.Since(began); took > 5*time.Second {
		t.Fatalf("took %s; the reasoning-only nested try should be cut after 1s", took)
	}
	if code != http.StatusOK || !strings.Contains(body, "from b") || strings.Contains(body, "thinking") || strings.Contains(body, "slow answer") || backup.n != 1 {
		t.Fatalf("%d %s (backup asked %d times)", code, body, backup.n)
	}
	r := lastRoute(s)
	if len(r.Nested) == 0 || r.Nested[len(r.Nested)-1].Rule == nil {
		t.Fatalf("no nested rule hit: %+v", r)
	}
	if len(r.Tries) != 2 || r.Tries[0].Fail != failSlow || !strings.Contains(r.Tries[0].Error, "visible text or a tool call") || r.Tries[1].Status != http.StatusOK {
		t.Fatalf("tries %+v", r.Tries)
	}
}

// homeCands gives a candidate both waits of the place the rule has its
// model in: the innermost group's that sets one, the groups above the
// rule's own included, and none of the place it was in before.
func TestHomeCandsWaits(t *testing.T) {
	group := func(first, patience int) provider.Group {
		return provider.Group{ID: "x", FirstToken: first, Patience: patience}
	}
	for _, c := range []struct {
		name            string
		above, via      []provider.Group
		first, patience int
	}{
		{"none sets one", []provider.Group{group(0, 0)}, nil, 0, 0},
		{"above", []provider.Group{group(120, 40)}, nil, 120, 40},
		{"further in", []provider.Group{group(120, 40)}, []provider.Group{group(30, provider.PatienceOff)}, 30, provider.PatienceOff},
		{"further in sets none", []provider.Group{group(5, 6), group(120, 40)}, []provider.Group{group(0, 0)}, 120, 40},
	} {
		m := provider.Member{Provider: provider.Provider{ID: "a"}, Model: "alpha", Via: c.via}
		cs := []candidate{{rest: "a", model: "alpha", firstToken: 7, patience: 8}}
		homeCands(cs, []provider.Member{m}, nil, c.above)
		if cs[0].firstToken != c.first || cs[0].patience != c.patience {
			t.Errorf("%s: first token %d, patience %d; want %d, %d", c.name, cs[0].firstToken, cs[0].patience, c.first, c.patience)
		}
		if len(m.Via) != len(c.via) {
			t.Errorf("%s: the member's own groups changed", c.name)
		}
	}
}

// homeCands carries the slow-start mode from the innermost group that sets
// one, including the groups above a nested rule's own.
func TestHomeCandsFirstTokenMode(t *testing.T) {
	group := func(mode string) provider.Group {
		return provider.Group{ID: "x", FirstTokenMode: mode}
	}
	for _, c := range []struct {
		name       string
		above, via []provider.Group
		want       string
	}{
		{"none sets one", []provider.Group{group("")}, nil, ""},
		{"above", []provider.Group{group(provider.FirstTokenText)}, nil, provider.FirstTokenText},
		{"further in", []provider.Group{group(provider.FirstTokenText)}, []provider.Group{group(provider.FirstTokenContent)}, provider.FirstTokenContent},
		{"further in sets none", []provider.Group{group(provider.FirstTokenText), group(provider.FirstTokenContent)}, []provider.Group{group("")}, provider.FirstTokenContent},
		{"outer unset keeps inner", []provider.Group{group("")}, []provider.Group{group(provider.FirstTokenText)}, provider.FirstTokenText},
	} {
		m := provider.Member{Provider: provider.Provider{ID: "a"}, Model: "alpha", Via: c.via}
		cs := []candidate{{rest: "a", model: "alpha", firstTokenMode: provider.FirstTokenText}}
		homeCands(cs, []provider.Member{m}, nil, c.above)
		if cs[0].firstTokenMode != c.want {
			t.Errorf("%s: first token mode %q, want %q", c.name, cs[0].firstTokenMode, c.want)
		}
		if len(m.Via) != len(c.via) {
			t.Errorf("%s: the member's own groups changed", c.name)
		}
	}
}
