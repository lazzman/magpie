package update

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"strings"
)

func releaseBundlesURL(asset Asset) string {
	address := asset.URL
	if asset.GitHub != "" {
		address = asset.GitHub
	}
	rest, ok := strings.CutPrefix(address, githubWeb+"/"+releaseRepo+"/releases/download/")
	if !ok {
		return ""
	}
	tag, name, ok := strings.Cut(rest, "/")
	if !ok || name == "" || strings.Contains(name, "/") || !strings.HasPrefix(tag, "v") || parse(strings.TrimPrefix(tag, "v")) == nil {
		return ""
	}
	return githubWeb + "/" + releaseRepo + "/releases/download/" + url.PathEscape(tag) + "/" + siteBundles
}

func releaseBundles(ctx context.Context, address string, sum []byte) ([]json.RawMessage, error) {
	body, err := githubFile(ctx, address, "")
	if err != nil && ctx.Err() == nil {
		api, routeErr := apiRoute(ctx, Asset{URL: address})
		if routeErr == nil && api != "" {
			body, err = githubSmall(ctx, smallTry{u: api, accept: "application/octet-stream"})
		}
	}
	if err != nil {
		return nil, fmt.Errorf("%w: the personal Release's build attestations could not be read: %v", errUnattested, err)
	}
	var bundles []json.RawMessage
	for _, line := range bytes.Split([]byte(body), []byte("\n")) {
		line = bytes.TrimSpace(line)
		if len(line) == 0 {
			continue
		}
		if line[0] != '{' || !json.Valid(line) {
			return nil, fmt.Errorf("%w: the personal Release's build attestations are not JSON bundles", errUnattested)
		}
		bundles = append(bundles, json.RawMessage(line))
	}
	if len(bundles) == 0 {
		return nil, fmt.Errorf("%w: the personal Release has no build attestations", errUnattested)
	}
	if err := verifyAnyWith(bundles, sum, personalAttestID); err != nil {
		return nil, fmt.Errorf("%w: the personal Release's build attestations fail: %v", errUnattested, err)
	}
	return bundles, nil
}
