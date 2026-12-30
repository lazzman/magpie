package redact

import (
	"encoding/json"
	"net/http/httptest"
	"strings"
	"testing"
)

// Charles Cao's key on X, sent as a made-up key of its form.
const shapeKey = "sk_w3axCByTQgK1PxqPhfKTrJOLBqz6sbZv"

// sameForm says f has v's head, length and separators, and the same kind
// of character in each other place.
func sameForm(f, v string) bool {
	if len(f) != len(v) || keyHead(f) != keyHead(v) {
		return false
	}
	class := func(c byte) byte {
		switch {
		case c >= 'A' && c <= 'Z':
			return 'A'
		case c >= 'a' && c <= 'z':
			return 'a'
		case c >= '0' && c <= '9':
			return '0'
		}
		return c
	}
	for i := len(keyHead(v)); i < len(v); i++ {
		if class(f[i]) != class(v[i]) {
			return false
		}
	}
	return true
}

func sameValueForm(f, v string) bool {
	if len(f) != len(v) {
		return false
	}
	class := func(c byte) byte {
		switch {
		case c >= 'A' && c <= 'Z':
			return 'A'
		case c >= 'a' && c <= 'z':
			return 'a'
		case c >= '0' && c <= '9':
			return '0'
		}
		return c
	}
	for i := range v {
		if class(f[i]) != class(v[i]) {
			return false
		}
	}
	return true
}

func shapeOut(t *testing.T, s string, o Options) string {
	t.Helper()
	out, n := Mask(s, o)
	if n == 0 || strings.Contains(out, shapeKey) {
		t.Fatalf("not masked: %q", out)
	}
	return out
}

func TestShapeKeepsForm(t *testing.T) {
	Forget()
	t.Cleanup(Forget)
	o := Options{Secrets: true, Shape: true}
	const shortPassword = "A1b2C3"
	shortFake := o.shapedValue("PASSWORD", shortPassword)
	if shortFake == shortPassword || strings.Contains(shortFake, "{{") || !sameValueForm(shortFake, shortPassword) {
		t.Fatalf("six-character password didn't keep its form: %q", shortFake)
	}
	if got := Restore(shortFake, false); got != shortPassword {
		t.Fatalf("six-character password restored as %q", got)
	}
	out := shapeOut(t, "OPENAI_API_KEY="+shapeKey, o)
	f := strings.TrimPrefix(out, "OPENAI_API_KEY=")
	if strings.Contains(f, "{{") || !sameForm(f, shapeKey) {
		t.Fatalf("made-up key %q isn't of %q's form", f, shapeKey)
	}
	// the same made-up key every turn, as a vendor's cache needs
	if again, _ := Mask("key: "+shapeKey, o); again != "key: "+f {
		t.Fatalf("again %q, want %q", again, "key: "+f)
	}
	if got := Restore("use "+f+" here", false); got != "use "+shapeKey+" here" {
		t.Fatalf("restored %q", got)
	}
	// a hex key stays hex of its case
	for _, v := range []string{"9f2c4e1a7b3d5c8e9f2c4e1a7b3d5c8e", "ghp_Ab12Cd34Ef56Gh78Ij90Kl12Mn34Op56Qr78", "sk-proj-Xy12_ab-CD34ef56GH78ij90KL12mn34", "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"} {
		f, ok := shapeOf("API_KEY", v)
		hex := strings.Trim(v, "0123456789abcdef") == ""
		if !ok || f == v || hex && (len(f) != len(v) || strings.Trim(f, "0123456789abcdef") != "") || !hex && !sameForm(f, v) {
			t.Fatalf("%q as %q", v, f)
		}
	}
	// a word the model took for a secret, with no key's head and no digit,
	// goes as a placeholder: as a made-up word (Illuminate as Zedxkjcbko)
	// the agent read it as a name, not as something masked (#7973)
	for _, v := range []string{"Illuminate", "PurpleMonkey", "correct-horse-battery"} {
		if f, ok := shapeOf("SECRET", v); ok {
			t.Errorf("%q is a word, yet it went as %q", v, f)
		}
		Forget()
		out, _ := Mask("password: "+v, Options{Secrets: true, Shape: true, Model: (&fakeModel{values: map[string]string{v: "secret"}}).find})
		if strings.Contains(out, v) || !strings.Contains(out, "{{") {
			t.Errorf("%q went as %q", v, out)
		}
	}
}

// Off, the default, a key goes as a placeholder still; personal data and
// short or odd values do with it on.
func TestShapeOnlyForKeys(t *testing.T) {
	out := shapeOut(t, "OPENAI_API_KEY="+shapeKey, Options{Secrets: true})
	if !strings.Contains(out, "{{") {
		t.Fatalf("off: %q", out)
	}
	for _, c := range []struct{ kind, v string }{
		{"EMAIL", "rina.kowalczyk@kowalczyk.pl"},
		{"PHONE", "13800138000123456"},
		{"PASSWORD", "short"},
		{"SECRET", "sk-ab-cd"},  // 8, but 4 made up
		{"SECRET", "ghp_abcde"}, // 9, but 5 made up
		{"PASSWORD", "has / slash in it 12345"},
		{"PASSWORD", `quote"inside1234567`},
	} {
		if f, ok := shapeOf(c.kind, c.v); ok {
			t.Errorf("%s %q as %q", c.kind, c.v, f)
		}
	}
	out, _ = Mask("write to rina.k@kowalczyk.pl", Options{Personal: true, Shape: true})
	if !strings.Contains(out, "{{EMAIL_") {
		t.Fatalf("email: %q", out)
	}
}

func TestShapeValuesKeepSafeForm(t *testing.T) {
	Forget()
	o := Options{Personal: true, ShapeValues: true}
	const email = "rina.kowalczyk@kowalczyk.pl"
	const phone = "13800138000"
	if fake, ok := valueShapeOf("EMAIL", email); !ok {
		t.Fatalf("email isn't shape eligible: %q", fake)
	}
	if fake, ok := valueShapeOf("PHONE", phone); !ok {
		t.Fatalf("phone isn't shape eligible: %q", fake)
	}
	if fake, ok := valueShapeOf("PASSWORD", "A1b2C3"); !ok || !sameValueForm(fake, "A1b2C3") {
		t.Fatalf("six-character password isn't shape eligible: %q", fake)
	}
	shortPasswordFake := o.shapedValue("PASSWORD", "A1b2C3")
	if shortPasswordFake == "A1b2C3" || strings.Contains(shortPasswordFake, "{{") || !sameValueForm(shortPasswordFake, "A1b2C3") {
		t.Fatalf("six-character password didn't keep its form: %q", shortPasswordFake)
	}
	if got := Restore(shortPasswordFake, false); got != "A1b2C3" {
		t.Fatalf("six-character password restored as %q", got)
	}
	out, n := Mask("mail "+email+" phone "+phone, o)
	if n != 2 || strings.Contains(out, email) || strings.Contains(out, phone) || strings.Contains(out, "{{") {
		t.Fatalf("shape values: %q (%d)", out, n)
	}
	parts := strings.Split(out, " ")
	if len(parts) != 4 || !sameForm(parts[1], email) || !sameForm(parts[3], phone) {
		t.Fatalf("form changed: %q", out)
	}
	if again, count := Mask("again "+email+" "+phone, o); count != 2 || again != "again "+parts[1]+" "+parts[3] {
		t.Fatalf("not stable: %q, want %q", again, "again "+parts[1]+" "+parts[3])
	}
	if got := Restore("use "+parts[1]+" and "+parts[3], false); got != "use "+email+" and "+phone {
		t.Fatalf("restored %q", got)
	}
	if got := Restore("x"+parts[1]+"x", false); got != "x"+parts[1]+"x" {
		t.Fatalf("restored a shaped value inside a larger word: %q", got)
	}
	for _, c := range []struct{ kind, value string }{
		{"PHONE", "short"},
		{"PASSWORD", "has / slash in it 12345"},
		{"PASSWORD", "quote\"inside1234567"},
		{"TERM", "Jar"},
		{"API_KEY", shapeKey},
		{"EMAIL", "李雷@example.com"},
	} {
		if f, ok := valueShapeOf(c.kind, c.value); ok {
			t.Errorf("unsafe or excluded %s %q became %q", c.kind, c.value, f)
		}
	}
}

func TestShapeValuesKeepCustomWordsAndPluginKinds(t *testing.T) {
	Forget()
	t.Cleanup(Forget)
	const word = "Nightjar"
	wordOptions := Options{Words: []string{word}, ShapeValues: true}
	wordOut, n := Mask("Deploy "+word, wordOptions)
	if n != 1 || strings.Contains(wordOut, word) || strings.Contains(wordOut, "{{") {
		t.Fatalf("custom word wasn't sent as a made-up value: %q (%d)", wordOut, n)
	}
	wordFake := strings.TrimPrefix(wordOut, "Deploy ")
	if !sameForm(wordFake, word) {
		t.Fatalf("custom word form changed: %q to %q", word, wordFake)
	}
	if got := Restore(wordOut, false); got != "Deploy "+word {
		t.Fatalf("custom word restored as %q", got)
	}

	const category = "plugin:test:device-tag"
	const value = "AB-12-CD-987"
	const label = "DEVICE_TAG"
	pluginOptions := Options{
		Personal: true, ShapeValues: true,
		Kinds:       map[string]bool{category: true},
		PluginKinds: []PluginKind{{Kind: label, Cat: category}},
		ExtraModels: []PluginModel{{
			Kinds: map[string]PluginKind{"device_tag": {Kind: label, Cat: category}},
			Model: func(texts []string) [][]Found {
				out := make([][]Found, len(texts))
				for i, text := range texts {
					if at := strings.Index(text, value); at >= 0 {
						out[i] = []Found{{Start: at, End: at + len(value), Label: "device_tag", Score: 1}}
					}
				}
				return out
			},
		}},
	}
	pluginOut, n := Mask("asset "+value, pluginOptions)
	if n != 1 || strings.Contains(pluginOut, value) || strings.Contains(pluginOut, "{{") {
		t.Fatalf("plugin value wasn't sent as a made-up value: %q (%d)", pluginOut, n)
	}
	pluginFake := strings.TrimPrefix(pluginOut, "asset ")
	if !sameValueForm(pluginFake, value) {
		t.Fatalf("plugin value form changed: %q to %q", value, pluginFake)
	}
	if got := Restore(pluginOut, false); got != "asset "+value {
		t.Fatalf("plugin value restored as %q", got)
	}

	body := "{\"messages\":[{\"role\":\"user\",\"content\":\"Deploy " + word + " and asset " + value + "\"}]}"
	masked, n := MaskJSON([]byte(body), Options{
		Words: []string{word}, Personal: true, ShapeValues: true,
		Kinds: pluginOptions.Kinds, PluginKinds: pluginOptions.PluginKinds, ExtraModels: pluginOptions.ExtraModels,
	})
	if n != 2 || strings.Contains(string(masked), word) || strings.Contains(string(masked), value) || strings.Contains(string(masked), "{{") {
		t.Fatalf("JSON values weren't sent as made-up values: %s (%d)", masked, n)
	}
	if got := string(RestoreJSON(masked)); got != body {
		t.Fatalf("JSON restored as %s, want %s", got, body)
	}
}

func TestShapeValueCollisionFallsBackToPlaceholder(t *testing.T) {
	Forget()
	const email = "rina.kowalczyk@kowalczyk.pl"
	fake, ok := valueShapeOf("EMAIL", email)
	if !ok {
		t.Fatal("the email has no safe form")
	}
	mu.Lock()
	values[fake] = "someone.else@kowalczyk.pl"
	addShape(fake, shapeValuePrefix+"EMAIL")
	mu.Unlock()
	out, n := Mask(email, Options{Personal: true, ShapeValues: true})
	if n != 1 || strings.Contains(out, email) || strings.Contains(out, fake) || !strings.Contains(out, "{{EMAIL_") {
		t.Fatalf("collision wasn't rejected: %q (%d)", out, n)
	}
}

func TestShapeValuesJSONAndStream(t *testing.T) {
	Forget()
	const email = "rina.kowalczyk@kowalczyk.pl"
	o := Options{Personal: true, ShapeValues: true}
	body := "{\"messages\":[{\"role\":\"user\",\"content\":\"mail " + email + "\"}]}"
	masked, n := MaskJSON([]byte(body), o)
	if n != 1 || strings.Contains(string(masked), email) {
		t.Fatalf("masked %s (%d)", masked, n)
	}
	if got := string(RestoreJSON(masked)); got != body {
		t.Fatalf("restored %s, want %s", got, body)
	}
	var fake string
	mu.RLock()
	for key, value := range values {
		if value == email && strings.HasPrefix(shapes[key], shapeValuePrefix) {
			fake = key
			break
		}
	}
	mu.RUnlock()
	if fake == "" {
		t.Fatal("no shape value was registered")
	}
	chat := func(s string) string {
		b, _ := json.Marshal(s)
		return "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":" + string(b) + "}}]}\n\n"
	}
	text := "mail " + fake
	cut := len("mail ") + len(fake)/2
	events := []string{chat(text[:cut]), chat(text[cut:]), "data: [DONE]\n\n"}
	rec := httptest.NewRecorder()
	rec.Header().Set("Content-Type", "text/event-stream")
	w := NewWriter(rec)
	w.WriteHeader(200)
	for _, event := range events {
		w.Write([]byte(event))
	}
	w.Finish()
	var got strings.Builder
	for _, event := range strings.Split(rec.Body.String(), "\n\n") {
		data, ok := strings.CutPrefix(event, "data: ")
		if !ok || data == "[DONE]" {
			continue
		}
		var reply struct {
			Choices []struct{ Delta struct{ Content string } }
		}
		if err := json.Unmarshal([]byte(data), &reply); err != nil {
			t.Fatalf("event %q: %v", data, err)
		}
		got.WriteString(reply.Choices[0].Delta.Content)
	}
	if got.String() != "mail "+email {
		t.Fatalf("stream restored %q", got.String())
	}
}

// In a request body and back from the vendor's: a tool call's arguments,
// escaped, and a whole reply.
func TestShapeJSON(t *testing.T) {
	o := Options{Secrets: true, Shape: true}
	body := `{"messages":[{"role":"user","content":"OPENAI_API_KEY=` + shapeKey + `"}]}`
	out, n := MaskJSON([]byte(body), o)
	if n == 0 || strings.Contains(string(out), shapeKey) || strings.Contains(string(out), "{{") {
		t.Fatalf("%s", out)
	}
	f := string(out[strings.Index(string(out), "sk_"):][:len(shapeKey)])
	args, _ := json.Marshal(`{"cmd":"export OPENAI_API_KEY=` + f + `"}`)
	reply := `{"content":[{"type":"tool_use","input":` + string(args) + `},{"type":"text","text":"set ` + f + `"}]}`
	got := string(RestoreJSON([]byte(reply)))
	if strings.Contains(got, f) || strings.Count(got, shapeKey) != 2 {
		t.Fatalf("%s", got)
	}
	// what a vendor sealed is masked again as it was sent
	signed := `{"messages":[{"role":"assistant","content":[{"type":"thinking","thinking":"the key ` + shapeKey + `","signature":"Eqk1"}]}]}`
	out, _ = MaskJSON([]byte(signed), o)
	if !strings.Contains(string(out), "the key "+f) {
		t.Fatalf("signed: %s", out)
	}
	// a made-up key that came back unrestored isn't masked again
	if again, _ := Mask("OPENAI_API_KEY="+f, o); again != "OPENAI_API_KEY="+f {
		t.Fatalf("masked again: %q", again)
	}
}

// A stream that splits the made-up key, after one character too, reads as
// the key with the events as they came.
func TestShapeStream(t *testing.T) {
	o := Options{Secrets: true, Shape: true}
	out := shapeOut(t, "OPENAI_API_KEY="+shapeKey, o)
	f := strings.TrimPrefix(out, "OPENAI_API_KEY=")
	chat := func(s string) string {
		b, _ := json.Marshal(s)
		return `data: {"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":` + string(b) + `}}]}` + "\n\n"
	}
	pieces := []string{"key s", f[1:9], f[9:20], f[20:], " ok; ", f[:1], f[1:], "", "again " + f[:len(f)-1], f[len(f)-1:], "."}
	var events []string
	for _, p := range pieces {
		events = append(events, chat(p))
	}
	events = append(events, "data: [DONE]\n\n")
	rec := httptest.NewRecorder()
	rec.Header().Set("Content-Type", "text/event-stream")
	w := NewWriter(rec)
	w.WriteHeader(200)
	for _, e := range events {
		w.Write([]byte(e))
	}
	w.Finish()
	var text strings.Builder
	for _, ev := range strings.Split(rec.Body.String(), "\n\n") {
		d, ok := strings.CutPrefix(ev, "data: ")
		if !ok || d == "[DONE]" {
			continue
		}
		var e struct {
			Choices []struct{ Delta struct{ Content string } }
		}
		if err := json.Unmarshal([]byte(d), &e); err != nil {
			t.Fatalf("event %q: %v", d, err)
		}
		text.WriteString(e.Choices[0].Delta.Content)
	}
	// a made-up key ending as one starts, in some of them, isn't held at
	// its end once it has come whole
	mu.Lock()
	sk := "sk_Ab12Cd34Ef56Gh78s"
	values[sk], shapes[sk] = "sk_Zy98Xw76Vu54Ts32r", "SECRET"
	reindexShapes()
	mu.Unlock()
	t.Cleanup(func() {
		mu.Lock()
		delete(values, sk)
		delete(shapes, sk)
		reindexShapes()
		mu.Unlock()
	})
	if n := shapeTail("got " + sk); n != 0 {
		t.Fatalf("held %d of a whole key", n)
	}
	if n := shapeTail("got " + sk + " and s"); n != 1 {
		t.Fatalf("held %d of the next one's start", n)
	}
	want := "key " + shapeKey + " ok; " + shapeKey + "again " + shapeKey + "."
	if text.String() != want {
		t.Fatalf("text:\n got %q\nwant %q\n%s", text.String(), want, rec.Body.String())
	}
	if strings.Count(rec.Body.String(), "\n\n") != len(events) {
		t.Fatalf("events changed:\n%s", rec.Body.String())
	}
}

// A short key keeps its form too, and the settings' Try it shows what a
// request would send: the made-up key, not a placeholder (the owner's
// sk_abcdefg showed {{SECRET_…}} with the setting on).
func TestShapeShortAndPreview(t *testing.T) {
	f, ok := shapeOf("SECRET", "sk_abcdefg")
	if !ok || len(f) != len("sk_abcdefg") || !strings.HasPrefix(f, "sk_") || f == "sk_abcdefg" {
		t.Fatalf("sk_abcdefg as %q %v", f, ok)
	}
	const key = "sk_prevw9ZqX1mT3vB7nK2pLr4"
	o := Options{Secrets: true, Shape: true}
	text := "OPENAI_API_KEY=" + key
	got := Preview(text, o)
	want, _ := shapeOf("SECRET", key)
	mu.RLock()
	_, kept := values[want]
	mu.RUnlock()
	if kept {
		t.Fatal("preview kept the made-up key for Restore")
	}
	if !strings.Contains(got, want) || strings.Contains(got, "{{") || strings.Contains(got, key) {
		t.Fatalf("preview with Shape: %q, want %q in it", got, want)
	}
	if got := Preview(text, Options{Secrets: true}); !strings.Contains(got, "{{") {
		t.Fatalf("preview without Shape: %q", got)
	}
}

// 密钥 OPENAI_API_KEY=sk_… is found with its name: the name stays, the
// key after it is made up, and the key alone is put back, as a reply that
// names only the key has it.
func TestShapeKeepsAName(t *testing.T) {
	const key = "sk_nmdv8QpX2rT6yW4uZ1oKs"
	got := shaped("SECRET", "OPENAI_API_KEY="+key)
	f := strings.TrimPrefix(got, "OPENAI_API_KEY=")
	if f == got || !strings.HasPrefix(f, "sk_") || len(f) != len(key) || f == key {
		t.Fatalf("%q", got)
	}
	if back := Restore("the key is "+f, false); back != "the key is "+key {
		t.Fatalf("%q", back)
	}
	if got := shaped("SECRET", "OPENAI_API_KEY=a b c d e f"); !strings.HasPrefix(got, "{{") {
		t.Fatalf("a value with spaces made up: %q", got)
	}
}
