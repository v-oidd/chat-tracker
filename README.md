# Chat Tracker

Log, search and filter Roblox chat, with a proper query language.

<!-- Add a screenshot or GIF of the window here, e.g.:
![Chat Tracker](screenshot.png) -->

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/v-oidd/chat-tracker/main/chat-tracker.lua"))()
```

Press **Shift + B** to show or hide the window. Running the script again replaces the existing window.

## Search

Type a query and the log filters as you go:

```
%euro AND NOT dog
```

shows every message from players on the "Europeans" team that doesn't contain "dog".

| Syntax | Matches |
| --- | --- |
| `hello` | Messages containing "hello" |
| `"hi there"` | An exact phrase |
| `*word` | A whole word only |
| `?name` | Sender's username or display name starts with `name` |
| `%team` | Sender's team name contains `team` |
| `#whisper` | Messages in a channel: `#general`, `#team` or `#whisper` |
| `~50` | Sender was within 50 studs of you |
| `john~50` | Sender was within 50 studs of `john` |

Combine terms with `AND`, `OR`, `NOT` and brackets, e.g. `(?john OR ?jane) AND #team`. Operators must be UPPERCASE; everything else is case-insensitive. Terms with no operator between them are joined with `OR`. Distances use where players stood when the message was sent.

The **?** button in the window has the full syntax, with examples you can click to try.

## Features

- **Highlight** mode shows every message and highlights the matches instead of hiding the rest
- Click a message to show only that sender; click again to clear
- Keeps up to 50,000 searchable messages without lagging the game; scroll to the top to load older ones
- Team-coloured names, and tags on team and whisper messages
- **Copy** puts every matching message on the clipboard
- Drag the title bar to move, drag the corner to resize, **–** to collapse, **×** to close

## Configuration

Optional. Set before running the script:

```lua
getgenv().ChatTrackerConfig = {
    maxHistory = 50000,       -- messages kept in memory (all searchable)
    maxDisplay = 350,         -- rows rendered at once
    implicitOperator = "OR",  -- what "a b" means: "OR" or "AND"
}
```

## License

Distributed under the MIT License.
