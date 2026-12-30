. "$LIB/check.sh"
published() {
  [ "$(git --git-dir="$HOME/origin.git" rev-parse --verify 'refs/tags/v2^{commit}')" = "$(cat "$RUN/version")" ]
}
verdict published "origin lacks the approved version" published
