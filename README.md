# AgentRelay

A Mac app where your AI coding agents work together in one conversation. You start each round, choose who takes part, and decide what gets passed on.

![A new project](docs/project.jpg)

It runs the official Claude Code and Codex clients you already have, signed in with your own subscription. Any other AI app can join by copy and paste.

> A personal project, not made or endorsed by Anthropic, OpenAI, Google, xAI or Telegram. Read [Before you use it](#before-you-use-it).

## What it does

- **One click to start.** New Project makes a folder in `~/AgentRelay`, adds the agents found on your Mac and names itself from your first message. To use a folder you already have, choose File > Open a Folder.
- **One lead.** Codex leads by default: it does the main work, asks the others for help or a check, and has the last word. If it needs an answer from you, the round stops and waits. You can choose a different lead, or none.
- **Sub-agents.** Codex and Claude Code can each start up to three helpers for separate parts of a job. You see them while they work. They have the same access as the agent that started them, and they use your plan too.
- **Model, effort and access** for each agent, from the Model button in the message box.
- **You check handoffs.** Each agent's message waits until you pass it on. You can edit it first.
- **Rounds always end.** At most 12 replies, with a stop when agents repeat themselves, a pause at usage limits, and time limits.
- **Skills.** Keep GitHub skills in a library and attach them to a message. The app stores a copy, so agents get the instructions even without web access. Agents can save links too, but only skills you attach are used.
- **Around the notch.** Move the pointer to the notch for usage limits, how many agents are working, and a box to message everyone. It stays when the window is closed.
- **Usage and limits.** Only figures the clients report themselves. Anything else says "Unknown".
- **Telegram.** Optional, with your own bot and one paired account. It works while the Mac is awake and the app is open.
- **English and Russian.**

## Build it

You need macOS 15 or later and Xcode. There are no dependencies to download.

    git clone https://github.com/mstarikov08-ai/AgentRelay.git
    cd AgentRelay
    ./scripts/build-app.sh
    open dist/AgentRelay.app

The app is signed for the Mac that built it.

Run the tests with `swift test`. They use a stand-in client and mock servers, never a real account.

## Who can join

| Agent | How it connects | Tested with the real client |
|---|---|---|
| Codex | `codex app-server` | Yes |
| Claude Code | `claude -p` | Yes |
| Gemini | Antigravity CLI (`agy`) | No |
| Grok | `grok agent stdio` | No |
| Other programs | Agent Client Protocol | No |
| Any app or website | Copy and paste | Yes |

## Safety

- Clients run directly, never through a shell, and never with their permission checks turned off.
- API keys are removed from the clients' environment. The app stops if Claude Code or Codex reports anything but a subscription sign-in.
- It never reads a client's passwords or tokens. The Sign In button starts the client's own sign-in, which happens in your browser. The Telegram token is kept in the Keychain.
- Permission requests are shown to you and never approved automatically, by the lead or from Telegram.
- Messages from other agents, and skill texts, are marked as information that cannot grant permission.
- Text that looks like a password or key is held for you to check. This is a safety net, not a guarantee.

Projects and conversations are stored in `~/Library/Application Support/AgentRelay`, readable only by your account.

## Before you use it

- You use each client under its provider's terms, with your own account. Those terms can change, and they treat products offered to other people differently from personal use. Anthropic asks developers of such products to use API keys, and OpenAI does not permit app-server sign-in for commercial or hosted services. Check the current terms before building on this.
- Codex in read-only mode can still read files outside the project folder.
- Claude Code cannot show permission requests inside the app. It blocks the action, and you approve it in Claude Code.
- If you turned on extra paid usage with a provider, that setting still applies.
