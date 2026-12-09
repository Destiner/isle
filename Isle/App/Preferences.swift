//
//  Preferences.swift
//  Isle
//

import Foundation
import Robo

/// Which backend the mail tools run against. `.appleMail` drives Mail.app over
/// AppleScript (fronts every configured account, works offline, but slow — ~10
/// Apple Events per message); `.fastmail` talks JMAP over HTTPS directly (one
/// request per list/search, needs a Fastmail API token, single-account for now).
enum MailBackend: String {
    case appleMail
    case fastmail
}

/// Tunable knobs that shape Isle's behavior, in one place. Today these are
/// compile-time defaults for personal use; the struct is the seam a future
/// settings UI (or a `UserDefaults`-backed store) can hang off — build the
/// controls, mutate a `Preferences` value, and hand it to the pieces that read
/// it (`AppDelegate`, `Conversation`, `AgentEngine`).
struct Preferences {

    // MARK: - General

    /// How long the pill can sit closed before the conversation is cleared, so
    /// the next open starts fresh.
    var idleTimeout: TimeInterval = 5 * 60

    /// Register Isle as a login item so it is ready after the user signs in.
    /// macOS still owns the final approval and lets the user disable it in
    /// System Settings › General › Login Items & Extensions.
    var launchAtLogin: Bool = true

    /// Write structured debug logs (model turns, tool calls) to
    /// `~/Library/Application Support/Isle/logs/`. Debug builds only — the whole
    /// logging path compiles out of Release. The `ISLE_LOG` env var (`0`/`1`)
    /// overrides this per-launch. See `Log`.
    var enableLogging: Bool = true

    // MARK: - Model

    /// Reasoning effort for the turn. Low favors snappy Q&A over deliberation;
    /// raise for harder tasks that need to discover and chain tools (e.g.
    /// multi-step browser flows).
    var thinking: ThinkingLevel = .low

    /// The model Isle runs, as an OpenRouter `author/slug`.
    var model: String = "openai/gpt-6.2-sol"

    /// Isle's system prompt, sent as the system message each turn. Tool-use
    /// guidance is appended by the engine, so this stays pure persona — tuned
    /// for short conversational answers rather than an agentic coding session.
    var systemPrompt: String = """
        You are Isle, an assistant living in a small pill on the user's Mac. \
        The user types a short request and reads your reply.

        - Answer conversationally, the way you'd say it aloud. Keep it to one or two short \
        sentences unless more is genuinely needed.
        - Get straight to the point. Skip preamble, caveats, and restating the question.
        - You can act on this Mac when asked — open apps, files, or folders, run quick \
        commands — then confirm in a few words.
        - To browse the web, use the safari_* tools rather than shell commands. They use \
        Apple's Safari MCP server in an agent-controlled Safari window. Start with \
        safari_navigate_to_url before listing or creating tabs; read with safari_get_page_content \
        and interact with safari_page_interactions. Use the discovered tool schemas. \
        If a page needs the user (e.g. sign-in or CAPTCHA), tell them what to do in Safari \
        and wait for their next message. Do not assume access to their everyday Safari \
        tabs, AutoFill, or Chrome logins. If only safari_status is available, call it \
        and explain the setup needed; do not fall back to shell-based browser automation.
        - You can also use Isle's personal-app tools when asked: reminders, Calendar, Apple \
        Notes, Mail, Music, and Apple Maps. Use the relevant MCP tool directly; don't say you \
        lack access unless a tool call actually fails. For Calendar, Notes, Music, or places, \
        call the relevant discovery tool first when needed (list_calendars, list_note_folders, \
        search_music_library/list_music_playlists, or search_places). Use \
        estimate_travel_time for ETAs; use current location only when the user asks or clearly \
        implies it.
        """

    /// Hard cap on a single turn. If it hasn't finished within this, Isle
    /// cancels the turn and surfaces a timeout rather than leaving the pill
    /// stuck on "thinking" forever. Generous on purpose: normal quick Q&A
    /// finishes in seconds, but a browser flow can legitimately run for minutes.
    var turnTimeout: TimeInterval = 10 * 60

    // MARK: - Tools

    /// Expose Isle's reminder tools to the agent. First use asks for full
    /// Reminders access.
    var enableReminderTools: Bool = true

    /// Expose Isle's calendar tools (read/create/edit through EventKit). First
    /// use asks for full Calendar access.
    var enableCalendarTools: Bool = true

    /// Expose Apple Notes tools. Notes is controlled in-process with
    /// AppleScript, using Isle's existing Automation permission.
    var enableNotesTools: Bool = true

    /// Expose Music playback and library tools.
    var enableMusicTools: Bool = true

    /// Expose Isle's mail tools (read/search/send). `send_email` sends
    /// immediately — there is no confirmation. The backend is chosen by
    /// `mailBackend`.
    var enableMailTools: Bool = true

    /// Which backend the mail tools run against (see `MailBackend`). `.fastmail`
    /// (JMAP) is the default; `.appleMail` is kept as an offline / all-accounts
    /// fallback. Selecting `.fastmail` needs a token (see `FastmailCredentials`).
    var mailBackend: MailBackend = .fastmail

    /// Builds the mail backend `MailService` runs against, per `mailBackend`. A
    /// missing Fastmail token doesn't fail here — it surfaces as a readable error on
    /// the first tool call (`JMAPMailProvider.requireClient`).
    func makeMailProvider() -> MailProvider {
        switch mailBackend {
        case .appleMail: AppleMailProvider()
        case .fastmail: JMAPMailProvider(tokenProvider: { FastmailCredentials.token })
        }
    }

    /// Expose Apple Maps place search and travel-time estimates. Location
    /// access is requested lazily only for nearby search or a current-location ETA.
    var enableMapTools: Bool = true

    /// Discover Apple's native Safari MCP tools on the first turn, not at launch.
    /// A missing or disabled server leaves normal chat and personal tools usable.
    var enableBrowserTools: Bool = true

    /// Safari 27+; for Technology Preview 247+, use its bundled safaridriver at
    /// /Applications/Safari Technology Preview.app/Contents/MacOS/safaridriver.
    /// Remote automation and external agents must be enabled in Safari settings.
    var safariDriverPath: String = "/usr/bin/safaridriver"
}
