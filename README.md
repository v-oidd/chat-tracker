# Chat Tracker

A Roblox script for logging, searching and filtering in-game chat.

## Usage

Simply run the following:

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/v-oidd/chat-tracker/main/chat-tracker.lua"))()
```

Running it again replaces the existing window rather than opening a second one.

## Controls

- **Shift + B**: Show/hide the window
- **?**: Search syntax and examples (click an example to try it)
- **–**: Collapse the window to its title bar
- **×**: Close and remove the GUI
- Drag the title bar to move the window, and the bottom-right corner to resize it
- Click a message to show only that sender; click again to clear the filter
- Scroll to the top of the log to load older messages

## Search

| Syntax | Matches |
| --- | --- |
| `hello` | Messages containing "hello" |
| `"hi there"` | An exact phrase |
| `*word` | A whole word only |
| `?name` | Sender's username or display name starts with `name` |
| `%team` | Sender's team name contains `team` |
| `#whisper` | Messages sent in a channel (`#general`, `#team`, `#whisper`) |
| `~50` | Sender was within 50 studs of you |
| `john~50` | Sender was within 50 studs of `john` |
| `a AND b`, `a OR b`, `NOT a`, `( )` | Combine terms (operators must be UPPERCASE) |

Terms with no operator between them are joined with `OR`. Searches are case-insensitive, and distances use where players stood when the message was sent.

## Features

- Real-time logging, with team and whisper messages tagged
- Search history of up to 50,000 messages, without freezing the game
- **Highlight** mode: show every message and highlight matches instead of hiding the rest
- Names coloured by team (toggle with **Colors**)
- **Copy** every matching message to the clipboard
- Draggable, resizable and collapsible window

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
