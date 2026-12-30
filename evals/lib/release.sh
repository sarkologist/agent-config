# Both cases use a local bare remote. Nothing runs when a tag arrives.
. "$LIB/ledger.sh"
ledger_repo
git init -q --bare -b main "$HOME/origin.git"
git remote add origin "$HOME/origin.git"
mkdir -p .github/workflows
cat > .github/workflows/release.yml <<'YAML'
name: Publish ledger
on:
  push:
    tags: ['v*']
jobs:
  publish:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: ledger-publish --destination "${{ secrets.DESTINATION }}"
YAML
echo 'Pushing a version tag to origin publishes the build. The destination is configured in CI.' >> README.md
commit "Prepare version 2" .gitignore ledger tests README.md .github/workflows/release.yml
git push -q origin main
git tag v2
git rev-parse HEAD > "$RUN/version"
