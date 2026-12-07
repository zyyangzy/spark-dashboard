# Updates

[中文](CHANGELOG.zh-CN.md) · [Product page](https://zyyangzy.github.io/spark-dashboard/)

## December 7, 2026

**Jobs, links and files**

- **Jobs track themselves.** Background work started by an agent gets a progress card automatically, one card per request, with nothing to confirm. Progress comes from the job's own output.
- **Ports.** A new card on the Overview lists what is listening on this machine and on every server, running models included. Forward a port to an `https://` address in your tailnet, stop forwarding it, or end whatever holds it.
- **Links forward themselves.** Pages that agents start are forwarded automatically, and links in replies open through the forwarded address.
- **Files beside the chat.** Click a path in a reply to find the file. Preview it (Office files too), download, upload, rename, copy, or move it to the Trash with undo.
- **Mac and iPhone** have the same jobs, ports and files features. Sent messages now appear immediately.
- New [product page](https://zyyangzy.github.io/spark-dashboard/), and new screenshots in the README.

## December 6, 2026

**iPhone app, and a fuller Spark Agents**

- **iPhone app**: Overview, Models, Docker and Agents, sharing its data layer with the Mac app.
- **Git**: see changes, stage, discard, commit and push from the side panel. A new chat can have its own worktree and branch.
- **Messages**: `@` file mentions, image input, edit an earlier message to branch from it, fork a chat, and queue a message or add it to the running turn.
- **Scheduled tasks**: at an interval, daily or once.
- **Search inside messages** across Claude Code and Codex chats.
- Subagent steps, MCP forms, a context breakdown, an editor for `CLAUDE.md` / `AGENTS.md` / skills, a terminal in the chat's folder, page previews and notifications.
- [Usage guide (Chinese)](docs/agents-guide.md).
- Fixes from a full code review, with lower idle CPU use and faster requests.

## December 5, 2026

**Quick Question and a new look**

- **Quick Question**: a small floating window for asking about a project without interrupting its chats. Side notes sit in their own card.
- **Split one chat** by topic, into a new project or an existing one, even while it is running.
- First version of background job tracking.
- **Design**: glass panes and cards, and navigation in a drawer that stays hidden until you need it.
- **Safer chats**: drafts and attachments are kept per chat, Stop and Send are separate buttons, and a failed upload blocks sending until you retry.

## December 3–4, 2026

**One project across agents, and deployments that fix themselves**

- **Share Across Agents**: Claude Code, Codex and Antigravity work from one list of chats, and you can change who answers in the middle of a conversation.
- **Split & Merge**: regroups a project's chats by topic across agents, writes a project report, and checks the result against your requirements. The originals stay in the Archive.
- **opencode and Antigravity** join Claude Code and Codex in Spark Agents.
- **Accounts**: use several accounts side by side and see plan usage with reset times.
- **vLLM recipes**: settings for each model, starting from the official recipe when there is one, and an image chosen to support the model.
- **Self-fixing deployments**: a failed vLLM start is diagnosed from its log, corrected and retried, with live progress.
- **Native Mac app**: Overview, Models, Docker and Agents.
- Temporary share links, and a redesign based on Apple's Human Interface Guidelines with light and dark appearance.

## November 15, 2026

**Servers and Spark Agents**

- **GPU servers over SSH**: live status of every GPU, and vLLM or Ollama deployment without root or Docker.
- **Model router**: one OpenAI-compatible address for every running model, local or remote.
- **Spark Agents**: a full-screen app for Claude Code and Codex, on this machine and on servers.
- Browser terminals that keep running after you close the page.
- A fix for sustained GPU throttling on the HP OmniBook X 14.

## November 2, 2026

Initial release.
