# my-statusline

Claude Code status line script with pluggable segments for:

- current directory and git branch state
- model name
- configured effort level
- session uptime
- context window usage
- 5-hour and 7-day Claude.ai rate-limit usage

## Requirements

- Bash
- `jq`
- `git`

The script supports both GNU and BSD `date`/`stat` paths where needed.

## Install

Copy or symlink `statusline.sh` into your Claude config directory, then point Claude Code at it:

```json
{
  "statusLine": {
    "command": "bash \"$HOME/.claude/statusline.sh\""
  }
}
```

## Debug

By default, stderr is hidden to avoid status-line noise. Set this when debugging:

```sh
WAZA_STATUSLINE_DEBUG=1 bash "$HOME/.claude/statusline.sh"
```
