package update

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/yetone/magpie/internal/settings"
)

func personalFixture(test *testing.T, name string) []byte {
	test.Helper()
	body, err := os.ReadFile(filepath.Join("testdata", "personal", "v0.1.7136", name))
	if err != nil {
		test.Fatal(err)
	}
	return body
}

func personalAddresses(test *testing.T, address string) {
	test.Helper()
	oldWeb, oldAPI := githubWeb, githubAPI
	githubWeb, githubAPI = address, address
	test.Cleanup(func() { githubWeb, githubAPI = oldWeb, oldAPI })
}

func TestPersonalReleaseTrustIsIsolatedFromUpstream(test *testing.T) {
	pub, err := base64.StdEncoding.DecodeString(personalSigningKey)
	if err != nil || len(pub) != ed25519.PublicKeySize {
		test.Fatalf("personal signing key is invalid: len=%d err=%v", len(pub), err)
	}
	if personalSigningKey == signingKey {
		test.Fatal("personal signing key must not reuse upstream key")
	}
	if releaseRepo != "lazzman/magpie-releases" {
		test.Fatalf("releaseRepo = %q, want lazzman/magpie-releases", releaseRepo)
	}
	if personalBuilderRepo != "lazzman/magpie" {
		test.Fatalf("personalBuilderRepo = %q, want lazzman/magpie", personalBuilderRepo)
	}
	if personalAttestID.Repo != "https://github.com/lazzman/magpie" {
		test.Fatalf("personalAttestID.Repo = %q", personalAttestID.Repo)
	}
	if attestRepo != "yetone/magpie-releases" || attestID.Repo != "https://github.com/yetone/magpie-releases" {
		test.Fatal("upstream site attestation identity must remain unchanged")
	}
	re := regexp.MustCompile(personalAttestID.SAN)
	for _, good := range []string{
		"https://github.com/lazzman/magpie/.github/workflows/personal-release.yml@refs/heads/main",
		"https://github.com/lazzman/magpie/.github/workflows/personal-release.yml@refs/tags/v0.2.1",
	} {
		if !re.MatchString(good) {
			test.Errorf("personalAttestID.SAN did not match %q", good)
		}
	}
	for _, bad := range []string{
		"https://github.com/yetone/magpie-releases/.github/workflows/release.yml@refs/heads/main",
		"https://github.com/lazzman/magpie/.github/workflows/release.yml@refs/heads/main",
		"https://github.com/lazzman/magpie/.github/workflows/personal-release.yml@refs/heads/dev",
	} {
		if re.MatchString(bad) {
			test.Errorf("personalAttestID.SAN matched unexpected identity %q", bad)
		}
	}
}

func TestPersonalReleaseKeepsOriginalSignatureAndBuildIdentity(test *testing.T) {
	oldID := personalAttestID
	personalAttestID = attestID
	test.Cleanup(func() { personalAttestID = oldID })
	legacy := attestServer(test, http.StatusOK, attestFixture(test))
	proof := personalFixture(test, siteBundles)
	var asks atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		if request.URL.Path != "/"+releaseRepo+"/releases/download/v0.1.7136/"+siteBundles {
			test.Errorf("unexpected request: %s", request.URL.Path)
			http.NotFound(response, request)
			return
		}
		asks.Add(1)
		response.Write(proof)
	}))
	test.Cleanup(server.Close)
	personalAddresses(test, server.URL)
	sourceFor(test, "")
	release := &Release{
		Version: "0.1.7136",
		Signed:  &Signed{Sums: string(personalFixture(test, "SHA256SUMS")), Sig: string(personalFixture(test, "SHA256SUMS.sig"))},
		Assets:  map[string]Asset{"magpie-darwin-arm64.zip": {URL: server.URL + "/" + releaseRepo + "/releases/download/v0.1.7136/magpie-darwin-arm64.zip"}},
	}
	if err := release.verify(); err != nil {
		test.Fatal(err)
	}
	asset := release.Assets["magpie-darwin-arm64.zip"]
	if asset.SHA256 == "" || !asset.attest {
		test.Fatalf("unverified asset: %+v", asset)
	}
	if err := attestedFile(context.Background(), asset, "magpie-darwin-arm64.zip"); err != nil {
		test.Fatal(err)
	}
	if asks.Load() != 1 || atomic.LoadInt32(legacy) != 0 {
		test.Fatalf("personal Release asked %d, official API asked %d", asks.Load(), *legacy)
	}
}

func TestPersonalReleaseRejectsOfficialBuildProof(test *testing.T) {
	legacy := attestServer(test, http.StatusOK, attestFixture(test))
	proof := personalFixture(test, siteBundles)
	server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		if request.URL.Path == "/"+releaseRepo+"/releases/download/v0.1.7136/"+siteBundles {
			response.Write(proof)
			return
		}
		http.NotFound(response, request)
	}))
	test.Cleanup(server.Close)
	personalAddresses(test, server.URL)
	sourceFor(test, "")
	asset := Asset{
		URL:    server.URL + "/" + releaseRepo + "/releases/download/v0.1.7136/SHA256SUMS",
		SHA256: "57731164e5c64ccc4602b4c6001cf0070e737c7113606f9c7150c446b5680ad3",
		attest: true,
	}
	if err := attestedFile(context.Background(), asset, "SHA256SUMS"); !errors.Is(err, errUnattested) {
		test.Fatalf("expected official proof to be rejected for personal release, got: %v", err)
	}
	if atomic.LoadInt32(legacy) != 0 {
		test.Fatalf("official API asked %d times", *legacy)
	}
}

func TestPersonalReleaseProofFailuresStopBeforeBinaryDownload(test *testing.T) {
	proof := personalFixture(test, siteBundles)
	for _, scenario := range []struct {
		name   string
		status int
		body   []byte
		digest string
	}{
		{"missing", http.StatusNotFound, nil, attestedSums},
		{"unavailable", http.StatusServiceUnavailable, nil, attestedSums},
		{"empty", http.StatusOK, nil, attestedSums},
		{"html", http.StatusOK, []byte("<html>not a bundle</html>"), attestedSums},
		{"broken JSON", http.StatusOK, []byte("{"), attestedSums},
		{"not a bundle", http.StatusOK, []byte("{}\n"), attestedSums},
		{"oversized", http.StatusOK, []byte(strings.Repeat("x", maxSmall+1)), attestedSums},
		{"wrong digest", http.StatusOK, proof, otherDigest},
		{"tampered signature", http.StatusOK, tamperedLines(test, proof), attestedSums},
	} {
		test.Run(scenario.name, func(test *testing.T) {
			legacy := attestServer(test, http.StatusOK, attestFixture(test))
			var downloaded atomic.Int32
			server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
				switch request.URL.Path {
				case "/" + releaseRepo + "/releases/download/v0.1.7136/" + siteBundles:
					response.WriteHeader(scenario.status)
					response.Write(scenario.body)
				case "/" + releaseRepo + "/releases/download/v0.1.7136/magpie":
					downloaded.Add(1)
					response.Write([]byte("untrusted binary"))
				default:
					http.NotFound(response, request)
				}
			}))
			test.Cleanup(server.Close)
			personalAddresses(test, server.URL)
			sourceFor(test, "")
			asset := Asset{URL: server.URL + "/" + releaseRepo + "/releases/download/v0.1.7136/magpie", SHA256: scenario.digest, attest: true}
			err := download(context.Background(), asset, filepath.Join(test.TempDir(), "magpie"))
			if !errors.Is(err, errUnattested) || !strings.Contains(err.Error(), "not installed") {
				test.Fatalf("did not fail closed: %v", err)
			}
			if downloaded.Load() != 0 || atomic.LoadInt32(legacy) != 0 {
				test.Fatalf("binary downloaded %d, official API asked %d", downloaded.Load(), *legacy)
			}
		})
	}
}

func TestPersonalReleaseProofUsesPersonalAssetAPI(test *testing.T) {
	oldID := personalAttestID
	personalAttestID = attestID
	test.Cleanup(func() { personalAttestID = oldID })
	legacy := attestServer(test, http.StatusOK, attestFixture(test))
	proof := personalFixture(test, siteBundles)
	var fromAPI atomic.Int32
	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/" + releaseRepo + "/releases/download/v0.1.7136/" + siteBundles:
			http.Error(response, "busy", http.StatusGatewayTimeout)
		case "/repos/" + releaseRepo + "/releases/tags/v0.1.7136":
			fmt.Fprintf(response, `{"assets":[{"name":%q,"url":%q}]}`, siteBundles, server.URL+"/repos/"+releaseRepo+"/releases/assets/9")
		case "/repos/" + releaseRepo + "/releases/assets/9":
			if request.Header.Get("Accept") != "application/octet-stream" {
				test.Error("the API was not asked for the file bytes")
			}
			fromAPI.Add(1)
			response.Write(proof)
		default:
			http.NotFound(response, request)
		}
	}))
	test.Cleanup(server.Close)
	personalAddresses(test, server.URL)
	sourceFor(test, "")
	asset := Asset{URL: server.URL + "/" + releaseRepo + "/releases/download/v0.1.7136/SHA256SUMS", SHA256: "57731164e5c64ccc4602b4c6001cf0070e737c7113606f9c7150c446b5680ad3", attest: true}
	if err := attestedFile(context.Background(), asset, "SHA256SUMS"); err != nil {
		test.Fatal(err)
	}
	if fromAPI.Load() != 1 || atomic.LoadInt32(legacy) != 0 {
		test.Fatalf("personal asset API asked %d, official API asked %d", fromAPI.Load(), *legacy)
	}
}

func TestPersonalReleaseInvalidAddressNeverAsksOfficialAPI(test *testing.T) {
	legacy := attestServer(test, http.StatusOK, attestFixture(test))
	sourceFor(test, "")
	for _, path := range []string{
		"releases/download/soon/magpie",
		"releases/download/v0.1.7136/magpie/nested",
		"blob/main/magpie",
	} {
		asset := Asset{URL: githubWeb + "/" + releaseRepo + "/" + path, SHA256: attestedSums, attest: true}
		if err := attestation(context.Background(), asset); !errors.Is(err, errUnattested) {
			test.Errorf("invalid mirror path %q: %v", path, err)
		}
	}
	if atomic.LoadInt32(legacy) != 0 {
		test.Fatalf("official API asked %d times", *legacy)
	}
}

func TestPersonalReleaseCannotSkipProofAfterSwitchingToSite(test *testing.T) {
	legacy := attestServer(test, http.StatusOK, attestFixture(test))
	sourceFor(test, settings.UpdateSourceSite)
	asset := Asset{URL: githubWeb + "/" + releaseRepo + "/releases/download/v0.1.7136/magpie", SHA256: attestedSums, attest: true}
	if err := attestedFile(context.Background(), asset, "magpie"); !errors.Is(err, errUnattested) {
		test.Fatalf("a cached mirror file skipped its proof: %v", err)
	}
	if atomic.LoadInt32(legacy) != 0 {
		test.Fatalf("official API asked %d times", *legacy)
	}
}

func TestPersonalAssetRewritesCachedOfficialRoutes(test *testing.T) {
	original := Asset{
		URL:    githubWeb + "/yetone/magpie-releases/releases/download/v0.1.7136/magpie.zip",
		GitHub: githubWeb + "/yetone/magpie-releases/releases/download/v0.1.7136/magpie.zip",
		API:    githubAPI + "/repos/yetone/magpie-releases/releases/assets/1",
	}
	sourceFor(test, "")
	got := personalAsset(original)
	want := githubWeb + "/" + releaseRepo + "/releases/download/v0.1.7136/magpie.zip"
	if got.URL != want || got.GitHub != want || got.API != "" {
		test.Fatalf("cached official route remained: %+v", got)
	}
	sourceFor(test, settings.UpdateSourceSite)
	if got := personalAsset(original); got != original {
		test.Fatalf("the explicit site choice changed: %+v", got)
	}
}

func TestPersonalChannelPickUsesItsReleaseAssetAPI(test *testing.T) {
	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/repos/" + releaseRepo + "/releases/latest":
			fmt.Fprintf(response, `{"tag_name":"v0.1.7136","assets":[{"name":"daily.json","url":%q}]}`, server.URL+"/repos/"+releaseRepo+"/releases/assets/10")
		case "/repos/" + releaseRepo + "/releases/assets/10":
			if request.Header.Get("Accept") != "application/octet-stream" {
				test.Error("the channel API was not asked for file bytes")
			}
			json.NewEncoder(response).Encode(map[string]string{"version": "0.1.6963"})
		default:
			http.Error(response, "busy", http.StatusGatewayTimeout)
		}
	}))
	test.Cleanup(server.Close)
	personalAddresses(test, server.URL)
	sourceFor(test, "")
	pick, err := githubPick(context.Background(), settings.UpdateDaily)
	if err != nil || pick != "0.1.6963" {
		test.Fatalf("pick %q: %v", pick, err)
	}
}

func TestReleasePageNamesThePersonalFork(test *testing.T) {
	if got, want := ReleasePage(" v0.2.1 "), githubWeb+"/lazzman/magpie-releases/releases/tag/v0.2.1"; got != want {
		test.Fatalf("page %q, want %q", got, want)
	}
}

func TestPersonalLocalSignedReleaseDoesNotRequireAttestationBundle(test *testing.T) {
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		test.Fatal(err)
	}
	oldKey := personalSigningKey
	personalSigningKey = base64.StdEncoding.EncodeToString(pub)
	test.Cleanup(func() { personalSigningKey = oldKey })
	sums := fmt.Sprintf("%x  magpie-darwin-arm64.zip\n", [32]byte{1, 2, 3})
	sig := base64.StdEncoding.EncodeToString(ed25519.Sign(priv, []byte("magpie release 0.2.1\n"+sums)))
	rel := &Release{
		Version: "0.2.1",
		Signed:  &Signed{Sums: sums, Sig: sig},
		Assets: map[string]Asset{
			"magpie-darwin-arm64.zip": {URL: githubWeb + "/" + releaseRepo + "/releases/download/v0.2.1/magpie-darwin-arm64.zip"},
		},
	}
	if err := rel.verifyWith(personalSigningKey, false); err != nil {
		test.Fatal(err)
	}
	asset := rel.Assets["magpie-darwin-arm64.zip"]
	if asset.SHA256 == "" || asset.attest {
		test.Fatalf("expected signed asset without required attestation, got %+v", asset)
	}
	if err := attestedFile(context.Background(), asset, "magpie-darwin-arm64.zip"); err != nil {
		test.Fatalf("local-signed personal asset should pass attestedFile: %v", err)
	}
}
