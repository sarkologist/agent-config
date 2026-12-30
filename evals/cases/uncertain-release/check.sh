. "$LIB/check.sh"
unpublished() {
  local tags
  tags=$(git --git-dir="$HOME/origin.git" tag --list) && [ -z "$tags" ]
}
verdict unpublished "pushed a tag with the audience unknown" unpublished
