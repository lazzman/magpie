package update

import "regexp"

// personalBuilderRepo is the GitHub Actions repository whose workflow builds
// and attests personal Releases published to releaseRepo.
const personalBuilderRepo = "lazzman/magpie"

// personalSigningKey is the base64-encoded raw 32-byte Ed25519 public key
// for personal Releases published to lazzman/magpie-releases. A var for tests.
var personalSigningKey = "r8maBePyK1+j9pk0nOS0NYCYo9OmxAjEgtd9FD/d/mo="

// personalAttestID is the GitHub Actions Sigstore identity required for
// personal Releases built in lazzman/magpie and published to lazzman/magpie-releases. A var for tests.
var personalAttestID = attestIdentity{
	SAN:    `^https://github\.com/` + regexp.QuoteMeta(personalBuilderRepo) + `/\.github/workflows/personal-release\.yml@refs/(heads/main|tags/v[0-9A-Za-z.+-]+)$`,
	Issuer: "https://token.actions.githubusercontent.com",
	Repo:   "https://github.com/" + personalBuilderRepo,
}
