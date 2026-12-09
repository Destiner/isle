# Isle

A personal AI assistant for macOS and iOS.

https://github.com/user-attachments/assets/87d07a5b-06e3-49e5-ac81-d816c25507e2

## How it works

Isle runs an agent loop locally, using models through OpenRouter. It can work with your calendar, reminders, email, and maps. On macOS, it can also use Apple Notes, control music, browse the web through Apple’s Safari MCP server, and run shell commands.

Conversations carry context across turns. API credentials are stored in Keychain or supplied through environment variables.

## Tech stack

- **Swift + SwiftUI**, with AppKit on macOS
- **Robo**, an in-tree Swift agent engine
- **OpenRouter** for model inference
- **EventKit, MapKit, AppleScript, and Fastmail’s JMAP API** for personal tools
- **Apple’s native Safari MCP server** for macOS browser automation

## Safari browsing setup (macOS)

Browsing requires **Safari 27+** or **Safari Technology Preview 247+**. This uses Apple’s built-in server, not the third-party `safari-mcp` npm package. No Chrome or Node installation is needed.

1. In Safari **Settings → Advanced**, enable **Show features for web developers**.
2. In **Settings → Developer**, enable **Allow remote automation and external agents**.
3. Isle defaults to `/usr/bin/safaridriver --mcp`. For Technology Preview, change `safariDriverPath` in `Isle/App/Preferences.swift` to `/Applications/Safari Technology Preview.app/Contents/MacOS/safaridriver` and rebuild.

Isle discovers the server’s tools on the first conversation turn and exposes them as `safari_*` (navigation, page content, interactions, tabs, screenshots, JavaScript, and diagnostics). Discovery has a 10-second timeout. A missing, unsupported, or disabled server leaves normal chat and other tools available; browsing requests receive setup instructions, and Isle retries discovery on the next turn.

Safari manages an agent-controlled window. The previous Chrome headless/show/hide behavior is gone, and Chrome profile logins are not migrated. Do not assume access to everyday Safari tabs or AutoFill. When a page needs manual sign-in or a CAPTCHA, Isle asks you to complete it in Safari and waits for a follow-up. Screenshots are saved to temporary files and returned to the agent as file paths, not as model vision input.

See [Apple’s connection guide](https://developer.apple.com/documentation/safari-developer-tools/connecting-an-ai-agent-to-safari) and the [WebKit introduction](https://webkit.org/blog/18136/introducing-the-safari-mcp-server-for-web-developers/).
