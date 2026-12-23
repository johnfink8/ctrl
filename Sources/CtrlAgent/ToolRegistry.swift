import CtrlCore
import CtrlInference
import Foundation

/// Canonical Tier 1 tool definitions (sorted deterministically by name so Zone 0 never drifts).
public enum ToolRegistry {
    public static let tier1Tools: [ToolDefinition] = [
        ToolDefinition(
            name: "ask_confirmation",
            description: "Ask the user for explicit approval BEFORE executing any destructive, irreversible, shell-executing, financial, or external-sending action (e.g. sending Mail/Slack, deleting files, emptying trash, submitting terminal commands). Never narrate a confirmation question in prose — always call this tool.",
            parameters: [
                "type": "object",
                "properties": [
                    "summary": [
                        "type": "string",
                        "description": "Concise, concrete description of the exact action awaiting approval (including recipient/target/command).",
                    ],
                    "risk": [
                        "type": "string",
                        "enum": ["send", "delete", "shell", "payment", "quit", "other"],
                        "description": "Risk category.",
                    ],
                ],
                "required": ["summary", "risk"],
            ]
        ),
        ToolDefinition(
            name: "ax_press",
            description: "Press a button, tab, link, checkbox, or menu item listed in the Accessibility (AX) table using its table_id and #N element_id. Preferred over pixel clicking whenever the element is listed.",
            parameters: [
                "type": "object",
                "properties": [
                    "table_id": [
                        "type": "string",
                        "description": "Table identifier from the AX header (e.g. \"e1\").",
                    ],
                    "element_id": [
                        "type": "integer",
                        "description": "1-based element number #N from the AX table (e.g. 4).",
                    ],
                ],
                "required": ["table_id", "element_id"],
            ]
        ),
        ToolDefinition(
            name: "ax_set_value",
            description: "Focus and set text inside a text field, search field, or text area listed in the AX table. Optionally submit with Return (safe in search fields; gated in terminals and messaging apps).",
            parameters: [
                "type": "object",
                "properties": [
                    "table_id": [
                        "type": "string",
                        "description": "Table identifier from the AX header (e.g. \"e1\").",
                    ],
                    "element_id": [
                        "type": "integer",
                        "description": "1-based element number #N of the text field.",
                    ],
                    "text": [
                        "type": "string",
                        "description": "Text to enter into the field.",
                    ],
                    "submit": [
                        "type": "boolean",
                        "description": "If true, press Return/Confirm after setting the value. Default false.",
                    ],
                ],
                "required": ["table_id", "element_id", "text"],
            ]
        ),
        ToolDefinition(
            name: "get_ax_elements",
            description: "Capture a fresh Accessibility (AX) table for the frontmost app (or a named running app), optionally with a higher row limit when the target control wasn't in the initial 50-row table.",
            parameters: [
                "type": "object",
                "properties": [
                    "app": [
                        "type": "string",
                        "description": "Optional running application name or bundle ID. Omit for the frontmost app.",
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Max elements to list (default 50, max 150).",
                    ],
                ],
                "required": [],
            ]
        ),
        ToolDefinition(
            name: "key_chord",
            description: "Press a macOS keyboard shortcut or key combo (e.g. \"cmd+l\", \"cmd+t\", \"cmd+w\", \"return\", \"escape\"). Use for standard shortcuts rather than clicking menu items.",
            parameters: [
                "type": "object",
                "properties": [
                    "keys": [
                        "type": "string",
                        "description": "Key combination joined by '+', e.g. \"cmd+shift+t\" or \"return\".",
                    ],
                ],
                "required": ["keys"],
            ]
        ),
        ToolDefinition(
            name: "menu_bar",
            description: "Inspect (`action=\"list\"`) an app's native macOS menu bar commands and shortcuts, or invoke (`action=\"click\"`) a menu item by breadcrumb path (e.g. \"File > New Window\"). Use instead of guessing keyboard shortcuts.",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["list", "click"],
                        "description": "Whether to list menu items or click one by path.",
                    ],
                    "app": [
                        "type": "string",
                        "description": "Optional running application name or bundle ID. Omit for frontmost app.",
                    ],
                    "filter": [
                        "type": "string",
                        "description": "For action=\"list\": optional case-insensitive keyword filter (e.g. \"window\", \"find\").",
                    ],
                    "path": [
                        "type": "string",
                        "description": "For action=\"click\": breadcrumb path separated by ' > ', e.g. \"File > New Tab\".",
                    ],
                ],
                "required": ["action"],
            ]
        ),
        ToolDefinition(
            name: "open_app",
            description: "Launch or bring to front a macOS application (by name or bundle ID, e.g. \"Safari\", \"Terminal\") or open a local folder in Finder (e.g. \"Downloads\", \"~/Documents\").",
            parameters: [
                "type": "object",
                "properties": [
                    "app": [
                        "type": "string",
                        "description": "Application name, bundle ID, or folder path.",
                    ],
                ],
                "required": ["app"],
            ]
        ),
        ToolDefinition(
            name: "open_url",
            description: "Open an http:// or https:// URL in the default browser (or a mailto: draft). Never include private screen/clipboard data in query parameters.",
            parameters: [
                "type": "object",
                "properties": [
                    "url": [
                        "type": "string",
                        "description": "Valid http, https, or mailto URL.",
                    ],
                ],
                "required": ["url"],
            ]
        ),
        ToolDefinition(
            name: "query_app",
            description: "Read-only OS-native inspection of Safari, Chrome, Arc, Brave (active tab URL/title + open tabs), Finder (current folder + selected files), Mail (inbox unread + recent subjects), Notes (recent note titles), Calendar (today & tomorrow's events), or Reminders (incomplete items). Faster and cleaner than scrolling AX trees.",
            parameters: [
                "type": "object",
                "properties": [
                    "app": [
                        "type": "string",
                        "description": "App to inspect: \"Safari\", \"Chrome\", \"Arc\", \"Brave\", \"Finder\", \"Mail\", \"Notes\", \"Calendar\", \"Reminders\", or \"frontmost\".",
                    ],
                ],
                "required": ["app"],
            ]
        ),
        ToolDefinition(
            name: "read_clipboard",
            description: "Read the current plain-text contents of the macOS clipboard.",
            parameters: [
                "type": "object",
                "properties": [:],
                "required": [],
            ]
        ),
        ToolDefinition(
            name: "remember",
            description: "Persist a durable user preference or app-specific habit into ctrl's local SQLite memory so future sessions follow it automatically.",
            parameters: [
                "type": "object",
                "properties": [
                    "rule": [
                        "type": "string",
                        "description": "Concise rule to remember (e.g. \"Always open links in Safari\" or \"Prefer dark mode\").",
                    ],
                    "bundle_id": [
                        "type": "string",
                        "description": "Optional macOS bundle ID to scope this rule to one app (omit for global rules).",
                    ],
                ],
                "required": ["rule"],
            ]
        ),
        ToolDefinition(
            name: "scroll",
            description: "Scroll the active viewport or pane smoothly down, up, to the bottom, or to the top (automatically scaled to the live window/scroll-area height).",
            parameters: [
                "type": "object",
                "properties": [
                    "direction": [
                        "type": "string",
                        "enum": ["down", "up", "bottom", "top"],
                        "description": "Direction to scroll.",
                    ],
                    "pages": [
                        "type": "integer",
                        "description": "Optional number of pages to scroll (default 1 for up/down, 12 for bottom/top).",
                    ],
                ],
                "required": ["direction"],
            ]
        ),
        ToolDefinition(
            name: "search_history",
            description: "Full-text search over ctrl's own past session summaries in SQLite FTS5. Use ONLY to recall prior ctrl tasks/conversations — NEVER to find content inside live apps like chat clients, browsers, Mail, or Finder (use open_app/query_app/get_ax_elements for those).",
            parameters: [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Keywords to search in past task history.",
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Maximum results to return (default 5, max 20).",
                    ],
                ],
                "required": ["query"],
            ]
        ),
        ToolDefinition(
            name: "set_clipboard",
            description: "Write plain text to the macOS clipboard.",
            parameters: [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string",
                        "description": "Plain text to copy to the clipboard.",
                    ],
                ],
                "required": ["text"],
            ]
        ),
        ToolDefinition(
            name: "type_text",
            description: "Type Unicode text into the currently focused input field. Prefer ax_set_value when the target field is in the AX table.",
            parameters: [
                "type": "object",
                "properties": [
                    "text": [
                        "type": "string",
                        "description": "Text to type.",
                    ],
                ],
                "required": ["text"],
            ]
        ),
        ToolDefinition(
            name: "windows",
            description: "List open window titles across running apps and macOS Spaces (`action=\"list\"`), or switch to a specific window (`action=\"focus\"` with `app` and `title_contains`).",
            parameters: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["list", "focus"],
                        "description": "Whether to list open windows or focus one by title substring.",
                    ],
                    "app": [
                        "type": "string",
                        "description": "Optional for list; required for focus (running app name or bundle ID).",
                    ],
                    "title_contains": [
                        "type": "string",
                        "description": "For action=\"focus\": case-insensitive substring of the window title.",
                    ],
                ],
                "required": ["action"],
            ]
        ),
    ].sorted { $0.name < $1.name }
}
