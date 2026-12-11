#!/usr/bin/env bash
# Static checks of the website in site/: the rules of its content security policy, local links and
# anchors, the release line and the flow graphic on the start page. Renders nothing.
# Needs bash, grep, sed and awk. Changes nothing in the real repo.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAILED: $*" >&2; exit 1; }

# problems <site-dir> <version>: prints one line per problem found, nothing if the site is fine.
problems() {
  local dir="$1" version="$2" page name csp first_csp="" ref file anchor target css
  local pages=("$dir"/*.html)
  [[ -f "${pages[0]}" ]] || { echo "no pages in $dir"; return; }

  for page in "${pages[@]}"; do
    name="$(basename "$page")"

    # The policy forbids inline styles and scripts and anything from other servers.
    grep -n ' style="' "$page" | sed "s|^|$name: style attribute: |" || true
    grep -n '<style' "$page" | sed "s|^|$name: style element: |" || true
    grep -o '<script[^>]*>' "$page" | grep -v ' src="' | sed "s|^|$name: inline script: |" || true
    grep -noE '<[a-z][^>]* on[a-z]+="' "$page" | sed "s|^|$name: event handler: |" || true
    grep -noE '<(script|img|link|iframe|source|video|audio|object|embed)[^>]* (src|href)="(https?:)?//[^"]*"' \
      "$page" | sed "s|^|$name: external resource: |" || true

    # External links open in a new tab, without handing the new page a reference to this one.
    grep -noE '<a [^>]*href="(https?:)?//[^>]*>' "$page" | grep -v ' target="_blank"' \
      | sed "s|^|$name: external link without target=\"_blank\": |" || true
    grep -noE '<a [^>]* target="_blank"[^>]*>' "$page" | grep -vE ' rel="([^"]* )?noopener( [^"]*)?"' \
      | sed "s|^|$name: new tab without rel=\"noopener\": |" || true

    # Every page carries the same policy.
    csp="$(grep -o '<meta http-equiv="Content-Security-Policy" content="[^"]*"' "$page" || true)"
    [[ -n "$csp" ]] || echo "$name: no content security policy"
    if [[ -z "$first_csp" ]]; then first_csp="$csp"
    elif [[ "$csp" != "$first_csp" ]]; then echo "$name: content security policy differs"; fi

    # Ids are unique within a page.
    grep -o ' id="[^"]*"' "$page" | sort | uniq -d | sed "s|^|$name: duplicate id:|" || true

    # Local links and resources point to files that exist, anchors to ids that exist.
    while IFS= read -r ref; do
      case "$ref" in
        http://* | https://* | mailto:* | //*) continue ;;
      esac
      file="${ref%%#*}"
      anchor=""
      [[ "$ref" != *"#"* ]] || anchor="${ref#*#}"
      target="$page"
      if [[ -n "$file" ]]; then
        target="$dir/$file"
        [[ ! -d "$target" ]] || target="$target/index.html"
        [[ -f "$target" ]] || { echo "$name: link to a missing file: $ref"; continue; }
      fi
      if [[ -n "$anchor" && "$target" == *.html ]]; then
        grep -q " id=\"$anchor\"" "$target" || echo "$name: link to a missing anchor: $ref"
      fi
    done < <(grep -oE ' (href|src)="[^"]*"' "$page" | sed -E 's/^ (href|src)="//; s/"$//' \
      | sed 's/&amp;/\&/g')
  done

  # Style sheets load nothing from other servers either.
  for css in "$dir"/*.css; do
    [[ -f "$css" ]] || continue
    grep -nE '@import|url\((["'\'']?)(https?:)?//' "$css" \
      | sed "s|^|$(basename "$css"): external resource: |" || true
  done

  # The start page names the current release.
  grep -q "id=\"release\">Version $version, released on " "$dir/index.html" \
    || echo "index.html: the release line does not name version $version"
  grep -o 'maintenance-agent@v[0-9][0-9.]*' "$dir/index.html" | grep -v "@v$version\$" \
    | sed "s|^|index.html: workflow example with another version: |" || true
  grep -o 'setup-github.sh?ref=v[0-9][0-9.]*' "$dir/index.html" | grep -v "?ref=v$version\$" \
    | sed "s|^|index.html: setup command with another version: |" || true

  # Gateway setup must warn that API compatibility does not guarantee tool-use compatibility.
  grep -qF 'An Anthropic-compatible API shape does not guarantee tool-use compatibility;' \
    "$dir/index.html" || echo "index.html: no gateway compatibility warning"

  # The flow graphic: four steps in order, the third one forks into a push and needs-human.
  local flow
  flow="$(awk '/<ol class="flow"/ {on=1} on {print} on && /<\/ol>/ {exit}' "$dir/index.html")"
  if [[ -z "$flow" ]]; then
    echo "index.html: no flow graphic"
  else
    [[ "$(grep -c '<li class="flow-step' <<<"$flow")" == "5" ]] || echo "index.html: flow needs five boxes"
    grep -q 'class="flow-fork"' <<<"$flow" || echo "index.html: flow has no fork"
    grep -q 'flow-step flow-pushed' <<<"$flow" || echo "index.html: flow has no push exit"
    grep -q 'flow-step flow-stuck' <<<"$flow" || echo "index.html: flow has no needs-human exit"
    grep -q 'needs-human' <<<"$flow" || echo "index.html: flow does not name needs-human"
  fi
}

version="$(cat "$ROOT/VERSION")"

# The real site has no problems.
out="$(problems "$ROOT/site" "$version")"
[[ -z "$out" ]] || fail "website:"$'\n'"$out"

# broken <description> <expected text> <sed expression> [file]: a copy of the site with one change
# has to be reported, with the expected text. Proves that each check finds what it is meant to.
broken() {
  local what="$1" expected="$2" expr="$3" file="${4:-index.html}" copy="$T/site"
  rm -rf "$copy"
  cp -R "$ROOT/site" "$copy"
  sed -i.bak "$expr" "$copy/$file" && rm "$copy/$file.bak"
  cmp -s "$copy/$file" "$ROOT/site/$file" && fail "$what: the change did not apply"
  out="$(problems "$copy" "$version")"
  [[ "$out" == *"$expected"* ]] || fail "$what not reported, got: ${out:-nothing}"
}

broken "style attribute" "style attribute" 's|<main id="content">|<main id="content" style="color: red">|'
broken "style element" "style element" 's|</head>|<style>p {}</style></head>|'
broken "inline script" "inline script" 's|</head>|<script>alert(1)</script></head>|'
broken "event handler" "event handler" 's|<button type="button" class="icon-button"|<button onclick="x()" type="button" class="icon-button"|'
broken "external script" "external resource" 's|<script src="theme.js">|<script src="https://example.com/theme.js">|'
broken "external image" "external resource" 's|<img src="assets/icon.svg"|<img src="//example.com/icon.svg"|'
broken "external style" "external resource" 's|^body {|@import url("https://example.com/x.css"); body {|' style.css
broken "external link in the same tab" "external link without target" 's|<a href="https://cli.github.com" target="_blank"|<a href="https://cli.github.com"|'
broken "external link in the same tab on another page" "legal.html: external link without target" 's|privacy-statement" target="_blank"|privacy-statement"|' legal.html
broken "new tab without noopener" "new tab without rel" 's|<a href="https://cli.github.com" target="_blank" rel="noopener"|<a href="https://cli.github.com" target="_blank"|'
broken "differing policy" "content security policy differs" "s|form-action 'none'|form-action 'self'|" legal.html
broken "duplicate id" "duplicate id" 's|<h2 id="setup">|<h2 id="release">|'
broken "missing file" "link to a missing file" 's|href="legal.html"|href="legal2.html"|'
broken "missing anchor" "link to a missing anchor: #setup" 's|<h2 id="setup">|<h2 id="set-up">|'
broken "missing anchor on another page" "missing anchor: legal.html#privacy" 's|id="privacy"|id="data"|' legal.html
broken "wrong release" "does not name version" "s|>Version $version,|>Version 0.0.0,|"
broken "old example version" "workflow example with another version" "s|maintenance-agent@v$version|maintenance-agent@v0.0.1|"
broken "old setup command" "setup command with another version" "s|setup-github.sh?ref=v$version|setup-github.sh?ref=v0.0.1|"
broken "missing gateway compatibility warning" "no gateway compatibility warning" 's|An Anthropic-compatible API shape does not guarantee tool-use compatibility|Gateway behavior depends on your setup|'
broken "no flow" "no flow graphic" 's|<ol class="flow"|<ol class="steps"|'
broken "flow without fork" "flow has no fork" 's|class="flow-fork"|class="flow-split"|'
broken "flow without needs-human exit" "no needs-human exit" 's|flow-step flow-stuck|flow-step flow-other|'

echo "Site test passed"
