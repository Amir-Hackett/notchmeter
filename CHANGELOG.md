# Changelog

Every released version of Notchmeter, newest first. From 0.7.0 each section is that version's release notes, the same text the update alert and the GitHub release carry, copied from [`docs/release-notes/`](docs/release-notes); write a new version's notes there first and add them here. Earlier versions had no notes file, so each has one line taken from the commits its tag points at, and the GitHub release page has the rest.

## [0.9.42](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.42) — 2026-12-31

### Costs

- **Claude Opus 5.6 and Sonnet 5.6 have their own prices.** They were priced as Opus 5 and Sonnet 5, which put Opus 5.6 a quarter too high on input and output, and both models too high on cache reads.
- **Days already saved at a wrong price correct themselves.** The first time this version reads your transcripts, each day since December 21 that used those models takes the right figure, as long as it is one of the last 30 days, its transcripts are all still on your Mac, and version 0.9.0 or later saved it. Your cost for those days goes down, except where the difference is under a twentieth of a cent. Your token counts stay the same, unless a turn finished after the day was last saved.
- **Codex tokens are counted once.** Tokens written to the prompt cache were counted twice, a forked session counted its parent's turns again, and some older Codex versions wrote a turn down more than once. Archived sessions are now counted too.
- **OpenCode's current sessions are read.** OpenCode 2.7 writes its messages in a new place, where Notchmeter found no usage.
- **A Cursor request that states only what it was charged is no longer shown as free.**
- **A report for Claude alone holds Claude's spend alone.** `notchmeter claude`, the local API and the MCP server included every tool's spend in it.

### Two logins of one tool

- **A second login of Claude Code or Codex is shown beside the first.** Keep it in a folder of its own (`CLAUDE_CONFIG_DIR` or `CODEX_HOME`) and Notchmeter finds it, or add it under *Other logins* on the assistant's page in Settings. Each login has its own windows, name and switch. This was tested with two logins of one account, and not yet with two different accounts.

### Worth knowing

- **Codex days saved before this version keep the figure they had, even one that was too high.** A smaller count looks the same as a deleted session, so Notchmeter leaves the day alone.
- **Notchmeter asks for a star on GitHub once.** It is one line at the foot of the open panel, at least a day after you first answer something from the notch. It never appears while your screen is shared, and it does not come back.

## [0.9.41](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.41) — 2026-12-22

### Cursor

- **Reading Cursor's spend costs much less on a busy seat.** With *Also read Cursor's usage events* on, every read of Cursor's meter downloaded the last 30 days of usage events again and worked through all of them. On one seat with 6,557 events that was about 14 requests to cursor.com a minute and about 4% of a core, all day. Notchmeter now reads the 30 days once, then asks only for today's events and adds them to the days it already has. The whole 30 days are read again every hour, at midnight, and when the billing cycle changes.
- **A change Cursor makes to an earlier day can take up to an hour to show on the Cost card.** Today's spend is still read every time.

### Under the hood

- **With another user at the Mac, a finished turn reads the meter at most every 15 minutes.** A turn ending used to read its assistant's meter as often as every 30 seconds, even from a login that was switched out, where the timer already slows to 15 minutes. A limit hit or a quota resume is still read at once.

## [0.9.40](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.40) — 2026-12-09

### Under the hood

- **Switching apps costs Notchmeter much less with *Readouts* set to *Auto*.** Each time you switched apps, Notchmeter worked out how wide its readouts would be by drawing them again from scratch, and that was most of the work it did on a switch. It now keeps what it measured, and measures again when a readout changes and at least once a minute. Measured over two rounds of 40 app switches, Notchmeter's CPU time per switch fell from about 14 ms to about 5 ms.

## [0.9.39](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.39) — 2026-12-09

### Under the hood

- **Switching apps costs Notchmeter less with *Readouts* set to *Auto*.** To see how much of the menu bar the status items take, Notchmeter asked every running app, about 80 on an ordinary Mac, for its menu bar items each time you switched apps. It now remembers which apps have any and asks only those. The list is rebuilt when an app launches or quits, when the screens change, and after 60 seconds. Measured over two rounds of 40 app switches, Notchmeter's CPU time per switch fell from about 17 ms to about 14 ms.
- **An app that adds its first menu bar item a while after launching can take up to 60 seconds to be counted.**

## [0.9.38](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.38) — 2026-12-09

### Cursor

- **Mirroring Cursor's cards costs much less while an agent works.** With *Mirror Cursor's cards* on, Notchmeter read every Cursor window once a second for as long as any chat was in a turn, which on a long agent turn took about 15% of a core in Notchmeter and more in Cursor itself. It now reads only where a card can be. Not at all while the chat is still producing output, since a card holds the turn and the chat goes quiet first. Once the chat is quiet, every second for 30 seconds, every 3 seconds up to 2 minutes, then every 10 seconds. A chat whose end never registered is no longer read every second for the rest of the day. While a card is on a row or a chat is waiting on you, it reads every second as before.
- **A card can take about 2 seconds longer to appear.** Notchmeter waits for the chat to go quiet before it looks. A card that appears more than 2 minutes into a quiet stretch can take up to 10 seconds.

### Copilot

- **The panel no longer lists VS Code's extensions folder on every redraw.** Whether Copilot is installed is checked again only when `~/.vscode/extensions` changes.

## [0.9.37](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.37) — 2026-12-07

### Codex

- **A ChatGPT Enterprise workspace that caps Codex by spend now has a reading.** On such a workspace Codex reports no session or weekly window, only what you have used of the cap your admin set, and the Codex card read "Codex reported no usage windows". It now shows one *Spend limit* window: the share used, the figures in dollars or credits as the workspace states them ("$11.60 of $50"), and the reset. The plan reads "Enterprise".
- **The cap is paced over its month.** Codex does not say how long the cap runs. Its own status view calls it a monthly limit, so a cap that resets at the start of a month is taken to count that calendar month, which gives it a pace tick and a run-out projection. The length is tagged *inferred* on the card.

### Privacy

- **A window's note hides with the other figures on a shared screen.** With *Hide usage while the screen is shared or recorded* on, a note that states a figure, such as a spend window's "$11.60 of $50", stayed on the row and in what VoiceOver reads. It now goes with the rest. A note that only says why there is no figure ("No data") stays.

## [0.9.36](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.36) — 2026-12-04

### Cursor

- **Cursor's editor stops showing Screen Reader Optimized once a turn ends.** With *Mirror Cursor's cards* on, Notchmeter asks Cursor for its accessibility tree to read its cards, and Cursor takes that for a screen reader. Notchmeter used to keep the tree from the first read until the switch was turned off, so the badge stayed in Cursor's status bar all day. It now hands the tree back when no Cursor chat is in a turn, and asks again when the next turn starts. The badge still shows during a turn; setting `editor.accessibilitySupport` to `off` in Cursor's settings keeps the editor as it was the whole time.

## [0.9.35](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.35) — 2026-12-04

### Notch

- **Auto moves one readout across the notch before it gives up a side.** With *Readouts* set to *Auto*, a menu bar that left one side a few points short of its share sent every readout to the other side. A Focus icon appearing among the status items was enough: three readouts piled up left of the notch while the right had room for one. Auto now moves the fewest readouts across that will make the strip fit, and keeps at least one on each side. It moves the whole strip to one side only when the other has no room for a single readout, and gives up figures or assistants only after that.
- **The glow under the notch is gone.** The light that bloomed under the notch for news, blue for a wait and white for a finish, and the faint blue that stayed while a session waited, are removed, along with *Glow under the notch for news* in Settings › Notifications. News in the notch is the words beside it and the VoiceOver announcement. With *Show news in the notch* off, nothing is announced: before, the glow's switch kept the announcement going on its own.

## [0.9.34](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.34) — 2026-12-01

### Cost

- **Codex turns on GPT-6 models are priced.** The OpenAI price table stopped at GPT-5.6, so a Codex turn on any GPT-6 model counted as $0, and the Cost card read "Codex $0.00" with the model named as unpriced. All twelve GPT-6 rows on OpenAI's pricing page are now in: 6.2 Sol and Astra with their Law and Healthcare versions, 6.1 Sol and Terra, and 6 Astra, Sol, Luna, Cyber and Rosalind, each with its cache-write rate and the higher rate above 272K input tokens. Cache writes are priced at the 30-minute rate. The 12-hour write costs twice that and a Codex session does not record which one it bought, so a session that used 12-hour writes reads low.
- **An OpenAI model with no published price is estimated, and the card says so.** A Codex turn on a model OpenAI lists no price for used to count as $0. It is now priced at the listed model it is a version of (`gpt-5.4-cyber` at `gpt-5.4`'s rate, which probably reads low), or at GPT-6.2 Sol's rate when there is none. That last case is mostly `codex-auto-review`, the reviewer Codex runs in the background. The card's price line says "a family guess" whenever such a turn is in the range on show. OpenCode turns on an OpenAI login are estimated the same way. Codex run against another provider, a local model for example, is not estimated: an unlisted model there still counts as $0 and is named as unpriced.

## [0.9.33](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.33) — 2026-11-27

### Rings

- **Claude's rings fill from your own spend when Anthropic sends no limit.** On a login where Anthropic reports extra usage with no monthly limit and no session or weekly limit, the Claude ring had nothing to fill, and Settings had nothing else to pick. Claude now gets *Today's spend*: today's dollars against a usual day for you, the way Cursor's already works. A usual day is the middle value of the days in the last thirty on which you spent anything. It shows on the card. Up to three model rings (Opus, Fable or Sonnet, say: the ones you spent most on in the last thirty days) each compare that model's spend today with its own usual day. They stay off the card until you pick one for a ring in Settings. These are comparisons, not limits, so they never warn or notify. A ring you already picked stays as picked: if yours is set to *Extra usage*, choose *Today's spend* in Settings to see it fill. When Anthropic sends a session or weekly limit, those show as before and the spend rings are not added. The spend rings also wait until there is an earlier day of spend to compare with, and they need the Cost card switched on, since its scan is what keeps your spend history current.

## [0.9.32](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.32) — 2026-11-27

### Rings

- **Spend with no limit shows in dollars.** When an assistant reports money spent but no limit to measure it against, the figure beside its ring now shows the dollars ("$166") instead of "–". Claude's extra usage with no monthly limit set is the case that showed up first: on a seat where Anthropic sends no session or weekly limit, the Claude ring was left with nothing but a dash. Cursor's *Monthly usage* with no limit set, and Copilot's AI credits on a seat with no allowance, read the same way. The ring itself still draws empty, since there is no share to fill. Nothing spent yet still shows "–", and Codex's credits, which are a balance left rather than money spent, keep the dash too.

## [0.9.31](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.31) — 2026-11-22

### Cursor

- **Cursor agents that nobody is watching stay off the Sessions card.** A `cursor-agent -p` started by a script, a server or a launch agent has no terminal or window. Each run is also a new conversation. Until now, each one showed up on the Sessions card as a row named after its folder. The row couldn't be opened and kept moving around the list. Before it sends anything from a Cursor agent, Notchmeter now checks whether there's a terminal or an app above that agent. If it finds neither, it doesn't show the agent. Chats in the Cursor app and `cursor-agent` run in a terminal show as before, and requests waiting for your decision still go through.

## [0.9.30](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.30) — 2026-11-19

### Rings

- **Hide keeps the ring you picked.** Ticking *Hide* for a window under *Rings and windows* used to take its ring away too and put the next window in its place, so hiding the inner ring's window left a ring and a number you had not chosen. A window that a ring is set to now keeps that ring when you hide it: it leaves the card, and its figure leaves the notch and the menu bar item, and the ring stays. A hidden window that no ring is set to is drawn nowhere, as before. If you had already hidden a window a ring was set to, your rings stay as they are now. Picking a window for a ring still shows it again. Where figures are drawn with no ring beside them (the notch set to *Numbers*, the menu bar item set to *Text*), at least one always stays, even if every ring's window is hidden.

## [0.9.29](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.29) — 2026-11-19

### Rings

- **Show spend as dollars, a percentage, or both.** *Today's spend*, *Monthly usage* and Cursor's two model meters write their figure beside a ring in dollars ("$6"), because a percentage there can be read as a share of a limit and no limit stands behind it. That is still how they start, and it is now a choice: *Settings › Appearance › Usage display › Show spend as* offers *Dollars*, *Percent* ("7%", the share of a usual day or of the cycle before, which keeps counting past 100%) and *Dollars and percent* ("$6 7%"). The menu bar item follows the same choice. Both figures together are wider, so beside a crowded menu bar the second ring's figure gives way sooner.

## [0.9.28](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.28) — 2026-11-18

### Cursor

- **Cursor models and Other models fill a ring.** On a seat that meters nothing, Cursor reports both model meters at 0 % however much you spend, so they had no reading and a ring picked for them was empty. They are now read from Cursor's usage export, which names the model behind every request: Auto, Composer and Cursor's own models count toward *Cursor models*, and any model you pick by name (Claude, GPT, Grok and the rest) toward *Other models*. Each fills against a usual day of its own, the way *Today's spend* does, and the note gives both figures. Like *Today's spend* it is worked out on this Mac, not a limit of Cursor's, so it never warns that it is running out. A meter you have not used in the last thirty days still has nothing to compare against and stays empty.
- **A ring pick sticks.** On a Cursor seat that meters nothing (an Enterprise seat billed on-demand), every choice in *Rings and windows* but *Today's spend* snapped back to it: a pick whose windows had no figure gave way to the one window that had, and on such a seat that is every pick. Whatever you pick is now what the ring shows. A choice with nothing to fill a ring is marked *draws an empty ring* in the menu, so an empty ring is one you asked for.
- **Monthly usage fills a ring.** The cycle's dollars had no limit to be measured against. Behind *Today's spend* they now fill against what the cycle before came to, once Notchmeter's history reaches back to that cycle's first day; the note gives both figures. Like *Today's spend* it is a comparison worked out on this Mac and not a limit of Cursor's, so it reads in dollars beside its ring and never warns that it is running out. *Team on-demand* is the team's spend, which this seat's history says nothing about, and keeps its dollars and no figure.
- **Two rings picked for one window swap.** Picking for the inner ring the window the outer ring shows used to drop the duplicate and put some third window in its place. The two rings now change places, as they do when you scroll on a ring.
- **Rings saved for the model meters are honoured.** If your rings were set to *Cursor models* or *Other models* on such a seat, they were showing *Today's spend* instead. A meter that now has a reading (above) shows it; a saved choice of meters with no reading yet is cleared once, so the ring keeps showing *Today's spend*.

## [0.9.27](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.27) — 2026-11-18

### Cursor

- **A ring pick sticks.** On a Cursor seat that meters nothing (an Enterprise seat billed on-demand), every choice in *Rings and windows* but *Today's spend* snapped back to it: a pick whose windows had no figure gave way to the one window that had, and on such a seat that is every pick. Whatever you pick is now what the ring shows. A choice with nothing to fill a ring is marked *draws an empty ring* in the menu, so an empty ring is one you asked for.
- **Monthly usage fills a ring.** The cycle's dollars had no limit to be measured against. Behind *Today's spend* they now fill against what the cycle before came to, once Notchmeter's history reaches back to that cycle's first day; the note gives both figures. Like *Today's spend* it is a comparison worked out on this Mac and not a limit of Cursor's, so it reads in dollars beside its ring and never warns that it is running out. *Team on-demand* is the team's spend, which this seat's history says nothing about, and keeps its dollars and no figure.
- **Two rings picked for one window swap.** Picking for the inner ring the window the outer ring shows used to drop the duplicate and put some third window in its place. The two rings now change places, as they do when you scroll on a ring.
- **Rings saved for the model meters keep showing Today's spend.** If your rings were set to *Cursor models* or *Other models* on such a seat, they have been showing *Today's spend*. That saved choice is cleared once, so they still do; pick the meters again in Settings if an empty ring is what you want.

## [0.9.26](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.26) — 2026-11-18

### Full-screen apps

- **The readouts step aside for VLC.** VLC's full screen (⌘F, with *Use the native fullscreen mode* off, which is how VLC 3.0 ships) is not a macOS full-screen Space: it stretches a window over the desktop and hides the Dock and the menu bar itself, and every other window stays on screen behind it. Notchmeter's rule asked that the covering app be the only one on screen, which that never is, so the rings stayed over the film with *Show over full-screen apps* off. The rule now also calls a display full-screen when a window covers it and the app has taken both the Dock's and the menu bar's windows away, which is what that mode and most games look like. Moving the pointer to the top edge brings the menu bar back, and with other apps' windows on screen behind the player the readouts come back with it; both go again once the bar has. Because that mode announces nothing to other apps, Notchmeter now also keeps looking while a window the display's width is on screen, which a player's is once it has fitted itself to the video; a player whose window is narrower than that is caught at the next app switch.

### Cost

- **Sonnet 5.5 and Haiku 5.5 are priced, and Haiku 3.5 is retired.** Both models reached Anthropic's pricing page after the 24 September snapshot, so a Sonnet 5.5 transcript line was priced as Sonnet 5 (right by chance on input and output, wrong on cache reads, which Sonnet 5.5 bills at 0.05x) and a Haiku 5.5 line at the family's newest row, Haiku 4.5, ten times its base rate. That base rate is the only one applied: Haiku 5.5's higher rate for prompts over 100,000 tokens is not modelled, so a request that large reads low. Both have rows of their own now, in the build and in the catalog. Haiku 3.5 left the page the same week and is kept at its last published rate for old transcripts. The weekly pricing check now also reads every priced model row on the page and fails on one the snapshot does not know, which is how these two went unnoticed from their launches on 28 September and 7 October.
- **Fable 5.2 and Mythos 5.2 are priced.** Both launched on 9 November at $8 and $40 per million tokens with a $0.20 cache read, and had no rows of their own, so their transcript lines were priced as Fable 5 and Mythos 5: a quarter too high on input and output, and five times too high on every cache read. Both have rows now, fast mode's $16 and $80 included, in the build and in the catalog, and the snapshot is dated 18 November. An unknown Fable or Mythos version falls back to this row, the family's newest.

### Cursor

- **Today's spend reads in dollars, against a usual working day.** On a Cursor seat that meters nothing, the ring is today's spend against a usual day. That usual day was the last thirty days' total divided by every calendar day in them, so the days nobody worked pulled it down and one heavy day pulled it up for a month; it is now the median of the days that spent anything. Beside the ring the figure is the money, *$15*, where it was a percentage that read as quota used next to a real limit. The countdown beside it, which only counted to midnight, and the dash for the empty window behind it are gone.

### Sessions

- **Dropping a file on the notch works.** 0.9.25 said it did, and it never did: inside the menu bar's band, the top 33 points of the display, macOS offers a drag only to windows at the menu bar's own level, the way a status item takes a drop, and the notch panel sits above that level so it can draw over the bar. A file dragged onto the rings fell straight through to whatever window lay behind them. A clear window at the bar's level now lies under the collapsed notch and takes the drag: the panel opens as the file comes over the rings, and the drop lands whether you let go on the rings, on the notch or on the panel below.

### Under the hood

- **Sparkle 2.10.1.** The updater framework moves from 2.9.6 to 2.10.1 (released 2026-10-25), which fixes delta updates re-applying file system compression on macOS 27 and an update installing early from a path in NFC-normalised Unicode. It requires macOS 12; Notchmeter requires 15.

## [0.9.25](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.25) — 2026-10-24

0.9.24 was tagged on 18 October, but its release run was stopped before anything was built and the tag was removed, so it was never offered as an update; these notes cover everything since 0.9.23.

### Cursor

- **The Cursor card reads your usage again.** Cursor now keeps its saved login encrypted (Cursor 3.27.12, seen 2026-10-24): the `cursorAuth/accessToken` row of its state database holds `cursor-safe-…` and Electron safeStorage's ciphertext where it held the token itself, and the card said *Cursor session token could not be decoded*. Notchmeter now unlocks it with the key Cursor keeps in your login Keychain, the "Cursor Safe Storage" item, under the rules Claude Code's login is read by: a timed refresh never raises the Keychain dialog, and the card says *click the Cursor ring or Refresh to allow the Keychain read*; that click asks once, and **Always Allow** keeps it quiet afterwards, where *Allow* asks again on the next read. *Ask for Keychain access*, on Claude Code's page, governs this dialog too. A plain token from an older Cursor is read as before and never touches the Keychain ([docs/privacy.md](docs/privacy.md)).
- **Several chats answered from the notch.** With two chats waiting at once, answering one chat's Run card closed the notch over the other's, which then waited unseen until the notch was clicked; the panel now moves onto the next chat's card. A question that came while another chat's approval held the panel sat behind the approval until it was answered or *Show the whole panel* pressed; answering the approval now moves the panel onto the question. The approval card names its chat under the header (with *Show what a session is working on* on; withheld with the figures), so two chats of one project asking at once can be told apart, and *Show the whole panel* says how many more are waiting: *Show the whole panel (1 more waiting)*. In the whole panel, VoiceOver reads the chat's name with each question card while more than one chat has a card up, since two questions with the same choices read alike.
- **No guessing at a quiet turn while Cursor's cards are read.** With *Mirror Cursor's cards* on and the Accessibility permission granted, a Cursor wait is the card itself, as Claude Code's is its hook, so a turn that goes quiet with nothing running is no longer shown as a possible wait and *Cursor may be waiting* is not sent for it. Settings says so in place of *Call a quiet Cursor turn a possible wait after*. Without the mirror or the permission, and for a chat on another machine, the guess stands in as before, with its muted projects and its longer spell after a false alarm.

### Sessions

- **Drop a file on the notch and it lands in a session's prompt.** Drag a screenshot, a log or a PDF onto the rings and the panel opens; let go and the file's path is typed into the prompt of the session that is waiting on you, or else the newest one with a terminal, with `@` in front for Claude Code so the file is read into the turn. Drop it on a row to pick the session. A tmux pane, iTerm2, kitty and WezTerm take the text directly, on the Automation grant the jump already holds; Terminal, Ghostty and an editor get it on the clipboard with the jump, and the panel says *paste it with ⌘V*. Off with *Drop a file on the notch to hand it to a session* under Settings › Assistants › Sessions. Notchmeter reads nothing from the file and sends nothing; the assistant treats it as any file you name in its prompt ([docs/features.md](docs/features.md#drop-a-file-on-the-notch)).
- **A finished row's clock counts from the finish.** Cursor goes on sending in-turn events after a chat's stop (a background terminal's, among others), and each one moved the row's clock, so a *Done* row read *0s* for as long as they came and changed place on every one. The row now clocks the finish itself for the ninety seconds of the tick, and its quiet since it last did anything once it is idle.

## 0.9.24 — 2026-10-18, tagged and never published

Its release run was stopped before anything was built and the tag was removed, so no installed copy was ever offered it; both of its changes ship in 0.9.25.

### Sessions

- **Drop a file on the notch and it lands in a session's prompt.** Drag a screenshot, a log or a PDF onto the rings and the panel opens; let go and the file's path is typed into the prompt of the session that is waiting on you, or else the newest one with a terminal, with `@` in front for Claude Code so the file is read into the turn. Drop it on a row to pick the session. A tmux pane, iTerm2, kitty and WezTerm take the text directly, on the Automation grant the jump already holds; Terminal, Ghostty and an editor get it on the clipboard with the jump, and the panel says *paste it with ⌘V*. Off with *Drop a file on the notch to hand it to a session* under Settings › Assistants › Sessions. Notchmeter reads nothing from the file and sends nothing; the assistant treats it as any file you name in its prompt ([docs/features.md](docs/features.md#drop-a-file-on-the-notch)).
- **A finished row's clock counts from the finish.** Cursor goes on sending in-turn events after a chat's stop (a background terminal's, among others), and each one moved the row's clock, so a *Done* row read *0s* for as long as they came and changed place on every one. The row now clocks the finish itself for the ninety seconds of the tick, and its quiet since it last did anything once it is idle.

## [0.9.23](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.23) — 2026-10-09

### Sessions

- **A session's row keeps its place while it works.** The Sessions card listed sessions by whichever was last heard from, and every tool call is heard, so two or three sessions at work changed places on every call and the eye lost the one it was on. Now the rows that need you come first, then the ones at work, then the idle, and inside each of those a row sits by the clock it shows: when its turn began, or, for an idle or just-finished row, when it last did anything. A row moves only when its state changes or a new turn starts.

## [0.9.22](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.22) — 2026-10-06

0.9.20 and 0.9.21 were test builds and were not offered as updates, so these notes cover everything since 0.9.19.

### Cursor's subagents

- **A subagent's work is on its conversation's row, not on a row of its own.** Cursor runs a subagent as a chat of its own that no window lists, and what that chat sends names it alone, so each subagent stood on the Sessions card as a second session beside the conversation that started it. Notchmeter now reads from Cursor's database which chat a new conversation works for, before that conversation is given a row, and a subagent's commands and thoughts are activity on its conversation's row.
- **A subagent's line says what it is working on.** Open the subagent chip on a Cursor row and a running subagent's line carries the name Cursor gives its task and the model it runs on, where Cursor's record of the subagent's chat gives them; every line said only *Subagent 1* before, and one nothing is known of still does. The name is shown as a title is: only with *Show what a session is working on* on and the screen not shared.
- A subagent still at work keeps its line: its ten minutes now run from when its own chat was last heard from, where a line used to go ten minutes after the subagent started, whatever it was doing. And the end of a subagent that is no longer listed does not take another's line off the row, which it did for any assistant whose subagents are named when they stop.
- The conversation's row no longer goes quiet while its subagent works, so it is not shown as one that *may be waiting* some 45 seconds into a subagent's run. A subagent finishing is not the turn finishing and gives no tick, and the row keeps the conversation's own model while a subagent runs on another.
- A command a subagent is held for under *Require notch approval* is answered on its conversation's row, and a held command is no longer taken off the notch by a subagent starting beside it.
- Where Cursor's database cannot say whose chat a conversation is, the subagent has a row as before, and the row goes as the subagent ends, where Cursor's hook names the chat it ran as. A subagent left running after its conversation's turn has ended moves that row's clock and nothing else. All of this is for Cursor on this Mac.
- What is read for it, through the same private copy as every other read of Cursor's state database: from a conversation's own record and that of each chat above it, the id of the chat it works for and one flag; and of a subagent's chat, the id of the tool call that started it and its name. It was worked out from Cursor 3.23.23's own code; Cursor's hooks reference documents none of it.

### Cursor's questions

- **A question Cursor asks is answered from the notch, and Cursor stays where it is.** With *Mirror Cursor's cards* on (Settings › Cursor) and its Accessibility permission given, the question is read from Cursor's own database, so its choices are buttons on the notch wherever Cursor's window is. Pick there and press **Continue**: Notchmeter finds Cursor's own card for the question, puts your picks on it and presses its Continue, without bringing Cursor forward. **Skip** works the same way. Without the permission, or with *Show what a session is working on* off, a question is shown as before, with **Answer in Cursor**.
- A pick is made on the notch and nothing is sent until **Continue**, as in Cursor, and Continue is held until every question on the card has a pick. The choices are lettered as Cursor's own card letters them, and the typed choice, *Other...*, takes you to Cursor, where it is typed.
- Where Cursor's own card cannot be reached, the row says *Could not reach this question in Cursor's window; answer it in Cursor*, nothing is sent, and the question keeps **Answer in Cursor**. That is a chat that is not the one its window is showing, a question card minimised to its header in Cursor, a window on another Space, or a question asked in Cursor's Agents window. A window behind another app's is read and pressed where it is (checked against Cursor 3.23.23); a minimised window, or a hidden Cursor, is the case that is not settled, since Cursor does not draw such a window and a card in it may not be there to press. Nor is an answer sent on a guess between two chats asking the same question.

### Fixes

- A question the agent asked with a word in bold or a command in it is no longer taken for a different question from the one Cursor's window shows.
- A question answered from the notch is not put back on its row by a read of Cursor's database taken in the moment before Cursor had written the answer.

## [0.9.21](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.21) — 2026-10-06

### Cursor

- **A subagent's work is on its conversation's row, not on a row of its own.** Cursor runs a subagent as a chat of its own that no window lists, and what that chat sends names it alone, so until now each subagent stood on the Sessions card as a second session beside the conversation that started it, named after its task and counted as one. Notchmeter now reads from Cursor's database which chat a new conversation works for, before that conversation is given a row, and a subagent's commands and thoughts are activity on its conversation's row, under the subagent line that row already had.
- The conversation's row no longer goes quiet while its subagent works. Everything the subagent did was heard on the other row, so some 45 seconds into a subagent's run the conversation was shown as one that *may be waiting*, with the hand and, where it is on, the notice.
- A subagent finishing is not the turn finishing: its end gives no tick and no *finished* notice, and the conversation's own turn is the only one that does.
- A command a subagent is held for under *Require notch approval* is answered on its conversation's row, and a held command is no longer taken off the notch by a subagent starting beside it.
- The row keeps the conversation's own model while a subagent runs on another. Cursor's two subagent events carry the subagent's model, and the row wore it until the conversation's next event.
- Where Cursor's database cannot say whose chat a conversation is, because it could not be read or holds nothing of the chat yet, the subagent has a row as before. While a subagent is known to be running the database is read again for up to a second and three quarters first, and such a row goes as the subagent ends, where Cursor's hook names the chat it ran as.
- What is read for this is the id of the chat a conversation works for and one flag, from the conversation's own record in Cursor's state database and that of each chat above it, through the same private copy as every other read of that file. Nothing a person wrote is read for it. It was worked out from Cursor 3.23.23's own code; Cursor's hooks reference documents none of it.
- This is for Cursor on this Mac. A Cursor on another machine that reports through the local API is as before, and a subagent left running after its conversation's turn has ended moves that row's clock and nothing else.

## [0.9.20](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.20) — 2026-10-06

### Cursor

- **A question Cursor asks is answered from the notch, and Cursor stays where it is.** The question is read from Cursor's own database, so its choices are buttons on the notch whether Cursor is in front, behind another app, minimised or hidden. Pick there and press **Continue**: Notchmeter finds Cursor's own card for the question, puts your picks on it and presses its Continue, without bringing Cursor forward. **Skip** works the same way. In 0.9.19 the choices were buttons only where the whole card could be read out of Cursor's window, and for a real question that failed: one with a file's name or a word in bold in it was not recognised, and kept **Answer in Cursor** even with Cursor in full view.
- A pick is made on the notch and nothing is sent until **Continue**, as in Cursor. A question with one answer moves its pick, and pressing the picked choice again unpicks it; a question with several keeps each. The notch now knows which kind a question is from Cursor's database, where 0.9.19 showed whatever Cursor's card did with each press. Continue is held until every question on the card has a pick, as Cursor's own does nothing before then.
- The choices are lettered as Cursor's own card letters them. The agent sometimes lists an *Other* of its own, which Cursor's card leaves out in favour of the typed choice it always adds; the notch leaves it out too, where 0.9.19 lettered every choice after it one on. The typed choice, *Other...*, ends each question and takes you to Cursor, where it is typed.
- Where Cursor's own card cannot be reached, the row says *Could not reach this question in Cursor's window; answer it in Cursor*, nothing is sent, and the question keeps **Answer in Cursor**. That is a chat that is not the one its window is showing, a question card minimised to its header in Cursor, a window on another Space, perhaps a window that is itself minimised, or a question asked in Cursor's Agents window, which draws its card another way that is not pressed yet. Nor is an answer sent on a guess: a card that offers the same choices for another question is not taken for yours, and when two chats are asking the same question, or two a word apart, and Cursor's windows do not say which card is whose, the row says so and nothing is sent until one of them has been answered in Cursor.
- A Cursor window behind another app's is read and pressed where it is, for a question as for Cursor's Run prompt, its mode switch and **Build**: Cursor keeps a covered window readable, and takes a press there (checked against Cursor 3.23.23). A minimised window, or a hidden Cursor, is the case that is not settled: Cursor does not draw such a window, and a card in it may not be there to press. Notchmeter now asks Cursor to bring a window up to date before it reads it for an answer, after any press from the notch, and once a second while a Cursor chat in a turn has said nothing for two seconds. The asking draws nothing and moves neither Cursor's pointer nor its keyboard focus. Where it does not bring a question's card, the row says so; a Run prompt or a mode switch it does not bring arrives as *Cursor may be waiting*, as before.
- Without the Accessibility permission for *Mirror Cursor's cards*, or with *Show what a session is working on* off, a question is shown as before, with **Answer in Cursor**.

### Fixes

- A question the agent asked with a word in bold or a command in it is no longer taken for a different question from the one Cursor's window shows, which in 0.9.19 could put the same question on two chats' rows when both were working in one workspace.
- A question answered from the notch is not put back on its row by a read of Cursor's database taken in the moment before Cursor had written the answer.

## [0.9.19](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.19) — 2026-10-05

### Cursor

- **A question Cursor asks is answered from the notch.** Each choice is a button, its letter in a chip as Cursor draws it and its words beside it, on up to four lines where the notch used to cut each to one. A press picks that choice on Cursor's own card, and the mark beside it is what Cursor then shows as picked, so a question with one answer moves its mark and one with several keeps them. Cursor's own **Skip** and **Continue** are under the choices: Continue sends the answers and the card goes, and is held until every question on the card has a choice picked, as Cursor's own does nothing before then. A pick does not send by itself, in the notch or in Cursor: Cursor's window does not say whether a question takes one answer or several. The choice whose answer is typed (*Other...*) takes you to Cursor, where it is typed. Before, the notch showed the question and its choices, each cut to a line, and one button, **Answer in Cursor**. It needs *Mirror Cursor's cards* and its Accessibility permission, as Cursor's other cards do.
- A card on which Cursor asks several questions at once shows all of them, each with its own choices. Before, such a card did not reach the notch at all.
- **A question reaches the notch when Cursor's window is minimised, or Cursor is hidden.** Cursor does not draw a window that is put away, so its card was not there to read and nothing arrived until the window came back. With *Mirror Cursor's cards* on, the app now also finds a waiting question in Cursor's own state database: the row says the chat is waiting, the notch opens on the question with its choices, and the waiting notification is sent, wherever the window is. Read that way it is shown with **Answer in Cursor**, which brings the window back, and the choices become buttons once the window can be read. The database is read through a private copy, as it is for the session token, so Cursor's live file is never opened, and only for the chats the app is already showing. A question that was on a row when the screen locked is still there after it. Cursor's Run prompt and its mode-switch card are still read from the window alone; from a window that is put away they arrive as *Cursor may be waiting* once the chat has gone quiet.
- With *Show what a session is working on* off, or with *Hide usage while the screen is shared or recorded* on while it is, a question's words are not shown, and its card keeps **Answer in Cursor** alone: Continue is not offered on a question that cannot be read.
- Nothing is pressed on a guess. A pick is made only against the card as the notch showed it, so a choice that changed in Cursor a moment before is not turned back over by a late click; the card is drawn again as it now is. A pick that cannot be read back, or a press Cursor will not take, says so on the row, and that card is answered in Cursor from then on.

### Fixes

- A press that Cursor's button would not take now says *Cursor would not take the press; answer it in Cursor*. Before, it said the card had changed, which it had not.
- A press is no longer counted as taken on a read of Cursor's window that came back short. Cursor's window is read again until a whole read shows the card gone.

## [0.9.18](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.18) — 2026-10-05

### Cursor

- **View Plan** on a Cursor chat's row now shows the plan in the notch: its name and Cursor's own summary of it, with **Open in Cursor** under it, and **Build** beside that while the plan is ready to build. Open in Cursor takes you to the plan and closes the notch. Before, View Plan opened the plan in Cursor behind a notch that stayed open over it, under *Open on click* until you clicked somewhere else, so it looked as if nothing had happened. With *Show what a session is working on* off, or with *Hide usage while the screen is shared or recorded* on while it is, a plan's words are not shown and View Plan goes straight to Cursor.
- A notch that opened on one of Cursor's own cards no longer closes when you click somewhere else, which left you to open the whole panel to reach Run. It stays until the card is answered, in the notch or in Cursor, or you put it away yourself: a click on the readouts beside the notch under *Open on click*, the pointer passing over it and away under *Open on hover*.
- A click on a session's row that jumps to its terminal, and **Answer in Cursor**, now close the notch as they take you there, as Open in Cursor does. A panel with a request waiting for Allow or Deny stays open.
- Cursor's page in Settings now says, under *Require notch approval for every command*, what that switch adds: it is not needed to answer Cursor from the notch, since *Mirror Cursor's cards* brings Cursor's own prompts there, and it asks about every command on top of those, including the ones Cursor would have run without asking. Before, the switch's name could be read as the only way to answer Cursor here. The line reads the same way in all eleven languages.

### Fixes

- A notch that opened on one card alone no longer shows the rest of the panel as it closes. After Allow or Deny on a request, the whole panel was drawn for a moment before the notch shut, at its full height, and most plainly with *Reduce animations* on. The closing notch now keeps the card it was open on, and draws nothing in place of a request that has been answered. A glance and one of Cursor's own cards close the same way and are covered by the same fix.
- Closing Settings, the Dashboard, the Welcome or the usage card while a request was waiting reopened the notch on the whole panel, with the request's card on top, and left it open after you answered. It reopens on the card alone and closes with the answer. Under *Always open* the panel comes back whole, with the card on top, as it shows any request.
- A session that stopped while its request was still on the notch, with *Glance* or *Open the panel* set for a finished turn, could leave the notch shut while the app took it for open, with the glance lost. The notch now stays open, on the finished turn's card under *Glance* and on the whole panel under *Open the panel*.
- With the panel open on two displays for the same request, the one under the notch still showed every part as it closed. It closes as the card, like the other.
- A panel opened and closed again within a moment, by the shortcut pressed twice or a request answered at once, no longer takes the keyboard after it has closed.
- Under *Always open* with *Glance* set, news that arrived while the panel was put away no longer comes back as a lone card the next time the panel opens.
- A request ending while the notch is standing aside for a full-screen app no longer brings the notch back over that app.
- A waiting or finished mark, or the nudge for a quiet Cursor turn, that fell due in the instant another was being retired could come up to thirty seconds late. It comes on time.

## [0.9.17](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.17) — 2026-10-04

### Cursor

- When Cursor shows one of its own cards, a Run prompt, a mode switch, an approval or a question, the notch opens on that card by itself, with its buttons, and stays open until the card is answered, in the notch or in Cursor, or you close it. It does not take the keyboard from the app you are typing in. Before, the card was only on the chat's row, so the notch had to be opened all the way to reach Run. It needs *Mirror Cursor's cards*. A panel that is already open keeps the card on its row, a request waiting for Allow or Deny keeps the panel, and a call you handed back with *Answer in Cursor* does not open the notch again.
- Pressing a button on one of Cursor's cards no longer makes the row jump. The card used to stay beside the note that said what was pressed for up to a second, a line taller, and then drop. It now leaves with the note, and its buttons are held while the press is on its way.
- On a seat with no published limit (an Enterprise seat billed on-demand, for one), the Cursor card shows the cycle's spend so far as *Monthly usage*, the figure Cursor's own page calls *Your monthly usage*: Cursor's number where it publishes one, against the member's spend limit where the team set one, and otherwise the usage export added up since the cycle began. A seat with an allowance already shows its cycle against the limit and is unchanged.

## [0.9.16](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.16) — 2026-10-04

### Cursor

- A question Cursor asks shows on its chat's row with its choices, so the row and the notch say the chat is waiting for you. **Answer in Cursor** brings Cursor forward; the question itself is answered there. It needs *Mirror Cursor's cards* and its Accessibility permission.
- When Cursor asks you to approve something that is not a command, a file written outside the workspace for one, the row says *Cursor is waiting for your approval* and what the approval is for. It used to say *Cursor is waiting to run a command* with no command under it.
- A Cursor chat in which five commands fail in a row, with no command working and no edit landing between them, says *May be stuck*.
- With several Cursor chats working at once in Cursor's Agents window, a mirrored card goes on the row of the chat the window names, when *Show what a session is working on* is on and Cursor has named the chat. It used to go to whichever chat spoke last, and still does otherwise.
- The question and the approval are read from Cursor's window as Cursor 3.23.12 draws them. A Cursor that draws them another way is left as it was: its own card, in Cursor.

### Fixes

- *May be stuck* is announced once for a run of failures, for every assistant. A wait in the middle of one, a permission prompt for example, used to make the notice and the strip say it again.

## [0.9.15](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.15) — 2026-10-03

### Cursor in the notch

Cursor's hooks report less than the other assistants': no task list, no plan, and no event that says it is waiting for you. This release reads the rest from Cursor itself.

- A Cursor plan shows on its chat's row when Cursor creates it, before it is built: its to-dos, **View Plan**, which opens the plan in Cursor, and **Build**. The to-dos are crossed off as Cursor finishes them, and one you tick in Cursor's plan editor is crossed off too.
- The turn that builds a plan is named for it, "Build: <plan>", not for the sentence Cursor submits.
- A Cursor row shows the chat's mode (Plan, Ask, Debug and the rest) as of its latest prompt, and a Background chip for a background agent.
- The compaction notice quotes the fill Cursor reports.

### Answering Cursor from the notch

Two switches on Cursor's page in Settings, both off until you turn them on:

- *Require notch approval for every command*: every shell command and MCP call Cursor runs waits for Allow or Deny on the session's row. *Answer in Cursor* hands one back to Cursor's own prompt, and so does a call nobody answers: Notchmeter never allows a call you did not answer.
- *Mirror Cursor's cards*: Cursor's own Run prompt (Skip, Run) and its switch-to-Plan-Mode card (Skip, Switch) appear on the row with Cursor's button labels, the Run card headed by the command it would run, and the one you pick is pressed in Cursor. With it on, the row's Build presses Build on the plan's card; without it, Build opens the plan in Cursor. It needs the Accessibility permission, re-reads the card before each press, and presses nothing if the card changed.
- Cursor's windows are read while a Cursor chat is in a turn and when you press Build, never while every chat is idle. While *Mirror Cursor's cards* is on, Cursor's editor shows Screen Reader Optimized unless `editor.accessibilitySupport` is off in Cursor's settings.

### Numbers

- Cursor's usage events are read defensively: a count that is negative, fractional, not a number or too large to hold is dropped instead of crashing the read, an amount is read only where the text holds one well-formed number, and an event dated outside 2020 to 2100 is skipped.

### Diagnostics

- The report has a `cursor:` line: the installed Cursor version, and for sessions, plans, run approval, mode switch, Build and View Plan, where each comes from on this Mac (the hook, Cursor's own files, Accessibility, or only opening Cursor).

### Fixes

- The offer that opens once after an update says "Updated to Notchmeter 0.9.15", not "New in": the usage card it offers has been there since 0.9.0.

## [0.9.14](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.14) — 2026-10-03

### The news across the notch

- A session that ends right after its turn keeps its name in the news. A `claude -p` run, or an agent that starts one every few minutes, used to be named by the temporary folder it ran in, often just "T"; it is now named by its prompt.
- A prompt that opens on a line of punctuation alone, such as a lone "-", is titled from the first line with words on it.
- The words fade where they stand before the strip goes back to its readouts, rather than passing across the camera housing on the way out.
- "Codex finished" fits whole: each assistant's symbol is measured as it is drawn.

### Answering from the notch

- The permission card says which assistant is asking: Claude, Codex or Copilot needs approval.

### Fixes

- With *Open on hover*, a panel opened with the keyboard shortcut stays open until the pointer has been in and gone again, or you close it. It used to close within a second when the pointer was elsewhere.

## [0.9.13](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.13) — 2026-10-02

### Every assistant's plan, crossed off as it goes

- Codex, Gemini CLI, Kimi Code, GitHub Copilot and OpenCode sessions now show their task list on the row, the way Claude Code's does: how far along it is, opening to the steps, with the finished ones crossed off.
- Cursor's too. Its hooks never report the to-do list, so Notchmeter reads it from the conversation's own transcript, with nothing to set up.
- A blocked step has a mark of its own. A cancelled step stays on the list, crossed out in grey, and is left out of the count.

### The model and compacting, for more assistants

- Codex, Cursor and OpenCode sessions show the model they run on, written the way you'd say it: GPT-5.5, Opus 4.7, Kimi K2.5.
- Codex, Kimi Code, Gemini CLI, Copilot and Cursor sessions show *Compacting* while the assistant summarises its context.

### Fixes

- A message from another agent, a background task or a command's output no longer becomes a session's title.

### Your hooks

- The new hook entries are added at the next launch while *Repair an out-of-date hook at launch* is on (it is by default), or with Repair in Settings › Integrations. Codex asks you to trust its changed hooks file again in `/hooks`. The OpenCode plugin updates itself.

## [0.9.12](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.12) — 2026-10-02

### Line icons in the Settings sidebar

- The Settings sidebar now draws simple line icons, with no coloured tiles behind them. The app's own sections are grey, and each assistant keeps the colour its rings wear, so the only colour in the list is your assistants'.

### A black Dashboard

- In Dark mode the Usage Dashboard now stands on the same black as the panel it opens from, rather than the system's grey. Light mode is unchanged.

### Fixes

- Settings: the search field keeps a gap under it while the page scrolls, so rows no longer run up against it.

## [0.9.11](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.11) — 2026-10-02

### Long names scroll through

- The news across the notch stays five seconds instead of four.
- A session's name too long for the room beside the notch now scrolls through once: it pauses so you can read the start, scrolls at a comfortable reading pace, and holds on the end. The news stays as long as that takes, up to seven seconds.
- *Scroll long names* (Settings › Notifications, under *News style*) turns it off. It is separate from *Reduce animations*, so you can keep other motion reduced and still read the whole name; left alone, it follows macOS's Reduce Motion.
- Everything new reads the same way in all eleven languages.

### A calmer Settings sidebar

- The app's own sections in Settings now share one graphite tile, so the only colours in the sidebar are your assistants', in the colours their rings wear.

## [0.9.10](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.10) — 2026-10-02

### Every symbol inside its rings

- With *Show assistant symbols in the rings* on, each assistant's symbol now sits in the middle of its rings however many there are. Until now it fit inside a single ring but went beside two or three, so one symbol sat inside its ring and the next beside it. With the setting on, the rings grow from 18 to 22 points, with thinner inner rings, to leave room in the middle.
- Each symbol is sized to fit inside its innermost ring and centred by its visible shape, so none sits off to one side or touches a ring.

## [0.9.9](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.9) — 2026-10-02

### News reads across the notch

- When a session waits for you or finishes a turn, the strip says so across the notch for four seconds: the assistant's symbol and what happened on the left, the session's name on the right. A long name ends in "…" where it runs out of room, instead of being cut off at the edge, which could turn "Finished" into "Fini".
- *News style* in Settings › Notifications chooses *Full*, which names the assistant and what happened ("Claude Code finished", "Claude Code needs approval"), or *Compact*, the symbols alone, which leaves more of the line to the session.
- While it shows, the line covers the menus beside the notch, and the readouts come back after.

### A quiet card when a login goes idle

- Claude Code renews its login only when claude runs in that Mac account, so in an account where it is rarely run, Notchmeter's Claude reading pauses. The card used to say so in orange, twice, with a warning beside the plan. Now the reading stays with one grey line saying how old it is and what renews it. Notchmeter still never renews the login itself, so nothing can sign Claude Code out.
- Everything new reads the same way in all eleven languages.

## [0.9.8](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.8) — 2026-10-02

### Fewer nudges you didn't need

- A session's right-click menu has *Don't nudge me for* its project. A possible wait there, a Cursor turn gone quiet or Claude Code's idle reminder, then sends no notification and no glance. A permission prompt or a question still reaches you. Settings › Notifications lists the muted projects, with *Nudge for all* to undo them.
- A Cursor session that goes on by itself after a nudge, without a command starting, was only thinking slowly. Its next nudge waits twice as long, up to three doublings and never past ten minutes; a nudge that was right, where a command starts next, takes one doubling back. A new conversation starts again from your setting. A muted project's ring still turns blue: muting stops the interruption, not the state.
- Both read the same way in all eleven languages.

## [0.9.7](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.7) — 2026-10-01

### A nudge reads like a nudge

- When a session only *may* be waiting, a Cursor turn gone quiet with nothing running or Claude Code's idle reminder, the glance in the notch is now one line: the assistant, the project, and a small jump back to the terminal. It settles after four seconds instead of six. A wait the session has actually stopped for, a permission prompt or a question, still opens the full card.
- How long a Cursor turn has to go quiet before it counts as a possible wait is now a setting: Settings › Notifications, *Call a quiet Cursor turn a possible wait after*, from 15 seconds to 10 minutes. It stays at 45 seconds until you change it. Claude Code's idle reminder keeps its own timing, which Claude Code sets.
- The new setting reads the same way in all eleven languages.

## [0.9.6](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.6) — 2026-09-27

### Two lines brought up to date

- The note under Settings › Appearance about scrolling over a ring now points at *Rings and windows* on each assistant's page, where the ring's choice is kept; it pointed at an Options section that no longer exists.
- With no assistant set up yet, the panel's line on getting started names OpenCode too, which needs no sign-in: installing it is enough.
- Both read the same way in all eleven languages.

## [0.9.5](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.5) — 2026-09-27

### The Usage Dashboard

- Resting the pointer on a bar now names that bar's day. Each day's hover area had come to cover the whole chart, so the tip named today whichever bar was under the pointer and kept it until the pointer left the chart; before 0.9.4 the line under the chart did the same.
- VoiceOver's frame for each day is that day's column, where it was the whole chart.

## [0.9.4](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.4) — 2026-09-27

### A week paced by its last day, not its busiest hours

- A weekly or monthly window is now projected at how far it rose over the last day, nights and breaks included, once the app has a day of its history. It used to be forecast at the pace of the hours you worked, which answers "if you work without stopping from now": a week spent mostly on the night it reset, and barely touched since, read as running out that afternoon. The ring's colour, the note beside the meter, the advice, the notifications, the dashboard, the command-line tool and the Claude Code status line all use this one projection, so none of them can disagree.
- The five-hour session is still projected at the pace of the hours you worked in it, now measured from each rise of the window rather than between two reads a few minutes apart. The figure moves in whole points, so any one-point step used to read as about 12% an hour however slowly the window was moving, and a figure flickering a point either way between two reads counted as a fresh rise each time it came back.
- A model already used up now leads the advice with where to go instead ("Fable weekly is 100%. Overall weekly is 56%. Switch models, not tools."), ahead of any forecast. It used to sit under one.

### The Usage Dashboard

- Resting the pointer on a bar names that day's figures in a tip over the chart, whatever else is pinned.
- A click pins a day's figures under the chart, and each further click pins another, in date order, so days can be read side by side. A second click on a pinned day lets it go; *Unpin all* or Escape lets them all go.

### Settings

- **Test in the notch**, under Notifications beside Test notification, sends a sample finished turn through the notch's own news: the words beside the notch, the glow under it and the VoiceOver announcement, under your settings as they stand. The line under it says whether it showed beside the notch, only glowed, or could not show.
- The search field's bottom edge is no longer cut off by the pane beneath it, in light or dark.

## [0.9.3](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.3) — 2026-09-25

### Settings, rows that open

- "Where each window comes from" on each assistant's page, and "Diagnostics" under Advanced, open like the rest of Settings reads: the whole row is the button, the title sits where every other title does, and a chevron at the right-hand edge, in line with the switches and menus below it, turns down as the row opens. It turns at once under Reduce Motion or Reduce animations. They used the small grey triangle in the left margin, which looked like a stray mark beside the label.
- A closed row is the same height as the rows around it, and VoiceOver says whether it is expanded or collapsed.

## [0.9.2](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.2) — 2026-09-25

### Settings, one set of icons

- Every tile in the Settings sidebar now carries a white symbol. The assistants' pages had black symbols on the light colours their rings wear beside the notch, under white symbols on the rest of the list, which made the sidebar read as two lists. Each assistant keeps its own colour, in the deeper tone its rings wear on the Paper theme, and every symbol clears 5:1 against its tile in light and dark.
- Symbols are drawn filled wherever they have a filled form, as the rest of the list already was.
- The Assistants row has its own grid symbol. It wore the terminal, which is Gemini CLI's own mark, one row above Gemini's page.

## [0.9.1](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.1) — 2026-09-25

### The Usage Dashboard, redrawn

- **The total leads.** The range's total is the largest figure in the window, with the range under it and the value line in the same card: "30 days: $412 of API-equivalent value on the $200 Claude Max 20x plan · 2.1x (estimate)", still marked the estimate it is. Daily average, peak day and today sit beside it, and move under it when the window is narrow.
- **The panel's colours, in place of the system blue.** Spend by model is drawn in each assistant's colour, and spend by project and the pin on a kept day in the accent chosen under Settings › Appearance › Theme, resolved the way the panel resolves it, under Increase Contrast too. Nothing in the window takes the system accent any more.
- **The panel's meters for the limits.** Every live limit is drawn on the meter the panel uses, with its pace tick and how much a day (or an hour, for the session window) lasts to the reset. The cards and captions are the panel's as well. The window follows the system appearance, light or dark, and both were measured for contrast.
- **Click a day to keep it.** Resting the pointer on a bar names that day under the chart, as before; a click keeps the day's figures there while you read the rest. A second click, Escape or *Unpin* lets it go. VoiceOver reads each day's bar as one element, with its total and its split by assistant, and pins it the same way.

### Also

- The dashboard's picture in docs/features.md and on notchmeter.com is current again. It was drawn on 2026-09-14 and showed the window before 0.9.0's value line; it is drawn from this version now.

## [0.9.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.9.0) — 2026-09-25

### Three more assistants

- **Kimi Code** has a ring, a card and a hook. The five-hour window, the week and the monthly pools come from the same endpoint Kimi Code's own `/usage` command reads, with the login the CLI already keeps on this Mac; the token is read, never refreshed. Where Kimi's two kinds of figure disagree about a window, the further-along one is shown. The hook goes into Kimi's TOML config with a backup, as every hook does.
- **OpenCode** is read from its own database on this Mac and nothing is written to it. Its spend joins the Cost card, its sessions appear from the database with no plugin installed, and an optional plugin (added from Settings, with a backup) reports turn ends and permission requests the moment they happen. On OpenCode Go, the plan publishes its limits but offers no way to read them, so Notchmeter works the meter out from your own turns at the Go page's published rates; every such window says "computed here", counts only this Mac, and can read higher than Go's own figure but never lower.
- **Gemini CLI and Antigravity are two rows now.** They were one ring that could show only one of them. Each is read under its own identity, so each shows its own quota, and the Gemini CLI hook lights Gemini CLI's ring. The old row's settings carry over to both once, and a Gemini CLI hook entry from an earlier version is repaired at launch.

### A page for each assistant in Settings

- Every assistant has its own page under Assistants in the sidebar, in the order you set: whether it is on, its rings and windows, its hook (status, snippet, Add or Repair), its sessions, its notifications, and where each of its windows comes from, in words.
- Four switches per assistant: **Read its sessions**, **Answer from the notch**, **Notify about its limits** and **Notify when it waits or finishes a turn**. Each sits under the app-wide switch of the same name and can only leave its own assistant out. **Read its sessions** covers every way a session reaches the card: its hook, the scan that finds sessions without one, and on Claude Code's page the Cowork tasks read from the Claude app.

### Sessions before any hook is installed

- The Sessions card no longer waits for a hook. With **Find sessions without the hook** on (it is, by default), the Claude Code, Codex, Cursor, Gemini CLI and Copilot sessions running in your terminals are listed from the first launch, each marked "detected". Such a row's working is a guess, it never shows a wait, and the card says what the hook adds: exact turn ends and answering from the notch.
- **Claude Cowork's tasks** are sessions too, read from the files the Claude app keeps for each one: finished when the task's log says so, working while a turn is open, idle otherwise, and never a wait. Off under Settings if you would rather not.

### More from Claude Code's hooks

- Claude Code's newer hook events reach the notch: a "Compacting" chip while a session compacts its context, the model in use and any switch Claude Code made on its own, a request for input from an MCP server (answered from the notch when it is a list of choices), idle teammates, a "may be stuck" mark after five tool calls fail in a row, refusals in auto mode, and a project or branch that changes after a `cd`. Repair, or the automatic repair at launch, adds the entries to your Claude Code settings with a backup.

### Themes

- Settings › Appearance › **Theme**, with a live preview: the panel in **Black** or **Paper**; a **Glassy**, **Smoked** or **Solid** material; a **Terracotta**, **Teal** or **Lilac** accent; usage as **Bars** or **Gauges**; and hour limits drawn on a clock. Every combination was measured for contrast, and Increase Contrast and Reduce Transparency still make the panel solid.

### The panel's controls

- Choose how many sessions are shown at once before "+N more", and whether a row leads with its title or its project.
- The closed notch has two modes, while an assistant works and when nothing is running: rings, numbers, assistant symbols or nothing.
- Scroll sideways over a readout to move its ring to the next window with a figure; a label names the window.
- A switch per connected display, under Settings › Appearance.
- The Cost row carries the last seven days as a strip of bars, with the days in words on hover and a chart split by assistant when opened.

### Six sounds

- Sounds come in six categories, each with its own sound, a Preview and a Silence box: Turn finished, Waiting reminder, Permission request, Question, Plan ready to approve and Limit alert. Your existing choices are kept. Two banners inside two seconds make one sound, except that a request or a limit still sounds after a finished turn.

### What the spend is worth, and a card to share

- The Cost card, the Simple panel's Cost row and the Usage Dashboard carry a value line: "30 days: $412 of API-equivalent value on the $200 Claude Max 20x plan · 2.1x (estimate)". The value is the card's own figure; the fee is the plan's published monthly price, read on 2026-09-24 and listed in docs/accuracy.md. A plan the table does not price gets no ratio rather than a guess.
- **Share usage card…** (in the Options menu, the Cost card's menu and the dashboard) draws a picture of a range of your usage to post: API value or tokens; today, 7 days, 30 days, this month or 90 days; feed, square or story; White, Black or Blue; an optional signature; a single day, with no series to chart, draws its split by assistant as one bar. It never carries a project, a prompt or a session title, and it says "API-equivalent estimate, not a bill". Once per version, after an update, the card opens by itself when the last thirty days hold at least a week of use; **Don't offer after updates**, or the switch in Settings › General, ends that.

### Prices that keep up between releases

- Once a day, while Settings › Appearance › Usage display › **Update model prices from notchmeter's catalog** is on (it is, by default), the app fetches this project's own price list, so a model that launches between releases is priced at its published rate within a day. The request carries nothing about you. The Cost card and the dashboard name the prices that priced the range on show, and turning the switch off leaves the built-in table and your overrides in charge.
- Opus 5.5 joins the built-in table, and the price snapshot moves to 2026-09-24.
- Claude Code's cost cache is rebuilt once on first launch, because every priced line now records the table that priced it.

### Costs in your currency, at today's rate

- Under Settings › Appearance › Usage display › Show costs in, a new **Fetch today's rate** switch (off by default) converts costs at the European Central Bank's daily euro reference rate instead of the rate you typed. It is fetched once a weekday after the ECB publishes, with no cookie and nothing about you in the request. The Cost card and the dashboard say which rate it was and its day, and the rate you typed stands in, saying so, before the first answer, while the ECB cannot be reached, for a currency it does not publish, and once its latest rate is over a week old.
- A budget keeps the currency it was typed in: the figure you set is the figure you see back, whatever the day's rate does.

### Send feedback

- Settings › General › **Send Feedback…** (also in the Options menu): a message, the diagnostics if you leave the box ticked, and the whole of what would leave shown first, with every project name, branch, session title, path and your home folder already replaced. Send opens the repository's Feedback issue form in your browser with the fields filled in, or a message to privacy@notchmeter.com in your mail app; nothing is filed or mailed until you send it there.
- It is not anonymous, and that is a decision rather than an oversight: Notchmeter has no server, so there is nothing to be anonymous through. An issue is filed under your GitHub account and a mail goes from your address, and the sheet says so before you send. Anonymous feedback would need a server of ours, which is a privacy decision of its own and not one this version makes.
- Copy puts the whole text on the clipboard, never cut to fit a link, for when no browser or mail app takes it.

### Also

- notchmeter.com has eight guides, each written to one question and stamped with the version it was checked on, and a page per assistant saying what the app shows for it and where every figure comes from.
- The privacy notice, in the app's docs and on the site, lists the two new requests (the price catalog and the ECB rate) and the two new vendors (Moonshot for Kimi Code; OpenCode is never asked anything) beside the ones it already named.

### Also in this update: everything from 0.8.0

0.8.0 was merged on 2026-09-24 but never tagged, so this is the first update to carry it. Its notes are in full in CHANGELOG.md; the short version:

- The panel opens on a **Simple** layout: one row per assistant with its most urgent figure, cost on one line and your sessions below. Click a row for everything behind it. The previous panel is still there as **Detailed** in Settings › Appearance › Panel layout. A header replaces the footer, and warnings sit on the row they are about.
- Sessions are grouped by project with the branch and terminal on a second line; the one that needs you is highlighted; each shows its context fill, its subagents and its task list; a Cursor chat that started before the app did is named from Cursor's own state.
- News in the notch: when a session needs you or finishes, the notch briefly widens to say so, with a soft glow underneath. Hover or click opens the panel on that session. Both can be turned off.
- **Allow always**: allow a request and add the rule Claude Code suggests in one step.
- A short guided tour on first launch, and again from Settings. Advice lines hide their figures while your screen is shared. Claude Desktop's Cowork sessions are priced once per response.

## 0.8.0 — 2026-09-24, merged as [#87](https://github.com/Amir-Hackett/notchmeter/pull/87) and never tagged; its changes first shipped in 0.9.0

### A simpler panel

- The panel now opens on a **Simple** layout: one row per assistant with its most urgent figure, cost on one line, and your sessions below, all on one surface. Click any row for everything behind it: every window, its pace and reset, where the figure came from, and the spend. The previous panel is still there as **Detailed** in Settings › Appearance › Panel layout.
- A header replaces the footer: the session count and when the next update is, with buttons for the Usage Dashboard, Settings and Options.
- Warnings sit on the row they are about instead of in a separate strip.

### Sessions, front and centre

- Sessions are grouped by project, with the branch and terminal on a second line.
- A Cursor chat whose prompt Notchmeter never saw (it started before the app did) now shows Cursor's own name for it, read from Cursor's local state while session titles are on and never while your screen is shared. Two untitled chats in one project are told apart by when each was first seen.
- Clicking a Cursor session brings Cursor's window for that project forward, and no other app. Cursor offers no way to open one particular chat from outside, and the row's help now says so.
- The session that needs you is highlighted.
- Each session shows its context fill when Claude Code's status line reports one.
- A chip lists the subagents running under a session.
- A session's task list shows as done/total, and opens to the checklist. It follows Claude Code's task tools, and Notchmeter's hook now also listens for them, so Repair (or the automatic repair at launch) adds one entry to your Claude Code settings.
- When no session is running, the card says so instead of disappearing.

### News in the notch

- When a session needs you or finishes, the notch briefly widens to say so ("notchmeter · Needs approval", "Finished") with a soft glow underneath. Hover or click opens the panel on that session. Both can be turned off in Settings, and the glow holds still under Reduce Motion.
- The news names the session by its title when titles are on, gives the name whichever side of the notch has room for it, and cuts a long name at its end rather than its middle.
- Optional assistant symbols inside the compact rings, for anyone who finds the colours hard to tell apart.

### Answering from the notch

- **Allow always**: when Claude Code suggests a rule, you can allow the request and add the rule in one step.
- Separate sounds for a permission request, a question and a plan ready for review.

### Also

- A short guided tour on first launch, and again from Settings.
- While your screen is shared, advice lines no longer show money or other figures.
- Cursor's Cost line no longer reports an unreadable export when you simply haven't used Cursor in the last 30 days.
- Claude Desktop's Cowork sessions are priced once per response. Their transcripts name the request id differently from Claude Code's, or leave it out, so a streamed Cowork response was counted once per content line, two or three times over. Responses are now grouped by message id alone, which is the rule Anthropic documents; Claude Code's own figures do not change, and the cost cache is rebuilt once on first launch.

## [0.7.9](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.9) — 2026-09-24

### Five more languages

- Notchmeter now speaks German, French, Spanish, Brazilian Portuguese and Russian, for eleven languages in all. Pick one under Settings › General › Language, or let it follow your Mac. These five were drafted without a native speaker; corrections are welcome as issues.

### Claude reads from Claude Code first

- When Claude Code's status line is installed and current, the session and weekly figures come from it and Claude's usage endpoint is not called on the timer. The endpoint is read only for what the status line doesn't carry (per-model weekly limits and extra-usage spend), at most every half hour and right after one of those resets, or when you press Refresh.

### Smaller updates

- Updates now download as a delta of about 1 MB instead of the full 11 MB app when you're on one of the last three versions. This starts with the next update after 0.7.9.

### Crash reports, kept on your Mac

- Settings › Advanced › Diagnostics shows the date of Notchmeter's last crash report, with **Copy crash report** (your home folder replaced by `~`) and **Show in Finder**. Nothing is sent anywhere.

### Fixes

- The Claude Code plugin's `get_limits` tool now works. Started as `notchmeter --mcp` through the command-line link, the app used to print its report and exit instead of starting the MCP server.
- A Cursor hook that sends an empty working folder now falls back to Cursor's own project folder.

### Also

- Notchmeter now needs macOS 15 Sequoia or later. Macs on macOS 14 stay on 0.7.8.
- The README is now a short page; everything it used to hold lives under `docs/`, alongside a new CHANGELOG, CONTRIBUTING guide and code of conduct.

## [0.7.8](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.8) — 2026-09-24

### A Sessions card that tidies itself

- An idle session that hasn't done anything for 30 minutes now drops off the list on its own, where before it stayed for up to four hours. If it does anything again, it comes straight back as it was.
- **Clear** in the Sessions header removes every idle and finished session in one click. Sessions that are working or waiting on you stay.
- Clearer status: a working session's dot pulses (it holds still under Reduce Motion), and an idle one is drawn dimmer with a dotted ring and reads "idle 12m", meaning how long it has been quiet rather than how old the session is.
- Sessions waiting on you are listed first, then working ones, then ones that just finished, then idle ones, so a pile of idle terminals can't push a working session off the card.
- A session removed from the list no longer comes back blank when Claude Code redraws its status line.

## [0.7.7](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.7) — 2026-09-21

### Remove a session from the list

- Hover a row in the Sessions card and click the ✕ where its time was, or right-click it for **Remove from the list**, to take it off the card. A conversation you closed in Cursor never tells Notchmeter it ended, so until now it stayed listed for hours.
- A removed session leaves the counts and the rings too. If it does anything again (a new prompt, a finished turn, any activity), it comes straight back as it was, so removing a session that's still working loses nothing.
- **Remove all idle sessions** in the same right-click menu clears every session that isn't working or waiting.
- A session holding a permission request or a question can't be removed: answer its card instead.

## [0.7.6](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.6) — 2026-09-21

### Cursor: a turn that may be waiting on you

- Cursor doesn't tell any other app when it stops to ask you to approve a command, so until now Notchmeter never knew. Now, when a Cursor turn goes 45 seconds without a sign of life and has no command running, Notchmeter treats it as a possible wait. You get **Cursor may be waiting**: the hand on the ring, the waiting notification (even with Cursor in front) and your glance card. It comes once per turn, and the next sign of life clears it, so approving the command withdraws the notification.
- It says "may" because a long model step with nothing running looks the same from outside. A command that's running, however long, never triggers it.
- To see signs of life, Notchmeter now also registers Cursor's shell, MCP, file-edit and agent-response hooks. The launch repair adds them to your `~/.cursor/hooks.json` by itself. They print nothing, so Cursor behaves exactly as before.

## [0.7.5](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.5) — 2026-09-21

### A glance is a card now

- **Glance** no longer opens the whole panel. When an assistant waits for you or a turn finishes, a glance opens one small card for that session: what happened, the notification's sentence, the prompt's first line, and **Jump to the terminal**. It settles by itself after a few seconds.
- 0.7.4's separate *Show a card* choice is folded into it. If you picked it, you are on Glance now and nothing changes for you. The choices are Do nothing, Glance (a card for a few seconds) and Open the panel.

### Fixes

- **Light appearance is readable.** On macOS 26, with Appearance set to Light, the card the panel opens in on an edge or top bar drew white text on light glass. Its glass is dark in every appearance now; the pill beside it still follows the setting.
- **The Accessibility repair alert no longer freezes the app.** While *Notchmeter's Accessibility permission belongs to an older copy* was on screen, hook events queued behind it. That included permission requests, which sat unanswered in the notch until the alert was dismissed. The alert is an ordinary window now: everything keeps working while it is up, and its buttons do what they did.

## [0.7.4](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.4) — 2026-09-21

### A card, not the whole panel

- *When an assistant waits for you, or a turn finishes* has a new choice: **Show a card (closes by itself)**. The notch opens on one small card for that session, the way a permission request opens on its own: the assistant, whether it is waiting or done, the same sentence the notification uses ("Claude Code finished a 12m turn in notchmeter"), the prompt's first line when titles are on, and a **Jump to the terminal** button when there is somewhere to jump to.
- The card settles by itself after a few seconds, like a glance, and stays while the pointer is on it. *Show the whole panel* under it opens everything else.
- A panel that is already open is left alone: the session's row and the advice line already say it there. A permission request or a question outranks the card.
- While the screen is shared the project and the prompt's line stay off the card, as they do in the notification.

## [0.7.3](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.3) — 2026-09-21

### All models, one pick away

- The ring pickers offer **All models** whenever an assistant reports two or more model meters with figures, whether or not those rows are showing on the card. Cursor hides its Cursor models and Other models rows by default when its included total is metered, so the one choice that covers both used to sit two Hide boxes away.
- Choosing All models shows the rows it combines, so the ring and the card always describe the same figures.
- Where both model meters are dead (a seat whose Cursor models and Other models read 0% however much it spends), there is nothing to combine and All models is not offered. Today's spend already counts every model on such a seat.

## [0.7.2](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.2) — 2026-09-21

### Clicking a session takes you to it

- A click on a Cursor or VS Code session in the Sessions card brings forward the window that session runs in, even with several windows open. Before, it only asked the app to come forward, which macOS often ignored and which could never pick a window.
- A session in Cursor's Agents window brings that window forward. Cursor offers no way for another app to open one particular local conversation in it, so the click stops at the window.
- For a terminal where Notchmeter can't select the session's tab, the click still brings the terminal forward, the way clicking its Dock icon does.
- A Cursor session running in Cursor shows one "Cursor" chip, not two.

### Behind it

- The hook sends the session's folder to the app only when the session runs in Cursor or VS Code, since that folder is what tells their windows apart. It stays on your Mac: never on a remote post, and never in the report, the local API or the log. docs/hooks.md lists it.
- The README's pictures render the same at any hour: the fixtures no longer pick up peak hours from the wall clock.

## [0.7.1](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.1) — 2026-09-20

### The icon

- Notchmeter has a Liquid Glass icon on macOS 26 and later: the same dark tile, notch and terracotta ring, now with the depth and the lighting Tahoe gives an icon, and a tinted variant for the appearances that ask for one. Every earlier macOS shows the icon it always showed.
- The website's mark is that icon too, rendered the way your Mac draws it rather than drawn flat.

Nothing else changed: 0.7.1 is 0.7.0 with the icon.

## [0.7.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.7.0) — 2026-09-20

Sparkle shows this file in the update alert, and the GitHub release page carries it too. Headings, paragraphs, lists, block quotes and code render there; tables and images do not.

### Answer Claude Code from the notch

- A permission request or a multiple-choice question from Claude Code (and a permission request from Codex or Copilot CLI) opens beside the notch as a card on its own, not the whole panel: **Allow** (⌘Y), **Deny** (⌘N), or the option you pick (⌘1…⌘9), *Answer in the terminal* to hand it back, and *Show the whole panel* for the rest. The card stays up while you read it, even if you click into the terminal; the terminal shows its own prompt meanwhile, so whichever you answer first wins. Once answered, the panel closes again. A request nobody answers falls back to the terminal's own prompt, as if the notch were not there.
- A **Sessions** card lists every running session with what it is working on (the prompt's first line, or the name Claude Code's status line carries before a prompt is sent), the terminal it runs in and how long the turn has taken; click a row to jump to that terminal window, tab or pane (iTerm2, Terminal, Ghostty, Warp, WezTerm, kitty and tmux are addressed directly; anything else is brought to the front).
- Each part has its own switch under Settings › Assistants › Sessions, and `docs/hooks.md` says exactly what the hook now sends: a prompt's first line as the session's title, a tool's name and a bounded summary of its input (never the raw input), a question's text and options, and the terminal's own identifiers. None of it reaches the log, the report file, the local API or `--json`.
- Claude Code's hook needs re-installing once for this: the Hooks row in Settings offers **Repair**.

### Sharper figures

- The run-out phrase names both days when a window crosses midnight; the headroom suffix is said once per strip and only for a paid plan; a `/limit-reset` reminder when the 5-hour window is spent and the week has room; a tokenizer caveat when a model-routing line compares models on different sides of the Claude 4.7 boundary.
- Prompt-cache diagnostics from the status line: misses, rewritten tokens and their cause on the Cost card, an advice line when they mount, and a `promptCache` object in `--json`.
- Cursor reads the current period's included spend from the dashboard's own endpoint, so an Enterprise on-demand seat meters what it really has; Copilot's credits join the Cost card; Antigravity tries the quota summary first and the two Code Assist hosts in turn.
- *Also poll Claude's usage endpoint* in Settings: off, the status line is the only Claude source and no request goes to Anthropic.

### The panel and Settings

- The first ring's figure sits beside the rings in the compact strip; tools with nothing to show are hidden until you add one; Settings has a search field and a Diagnostics group; the version moved from the panel footer to Settings › About; the terracotta accent replaces system blue; a first-launch Welcome window explains what is read and which permissions are asked for and why.

### Release

- Release notes ride in the appcast, so the update alert shows them; the Liquid Glass icon for macOS 26 when the build has Xcode 26's tools; a Claude Code plugin (`/plugin marketplace add Amir-Hackett/notchmeter`, then `/plugin install notchmeter@notchmeter`) that packages the skill and the MCP server.

## [0.6.1](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.6.1) — 2026-09-20

- Let a Cursor meter that reads 0 % behind Today's spend yield the rings to it.

## [0.6.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.6.0) — 2026-09-19

- The 0.5.0 follow-ups.

## [0.5.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.5.0) — 2026-09-19

- Audit fix batch.

## [0.4.7](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.7) — 2026-09-18

- Make the panel's quiet lines and a full share readable.

## [0.4.6](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.6) — 2026-09-18

- Stop calling a usual day a cap.

## [0.4.5](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.5) — 2026-09-18

- Give a Cursor seat with no included allowance a ring that moves.

## [0.4.4](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.4) — 2026-09-18

- Give the inner rings a colour of their own.

## [0.4.3](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.3) — 2026-09-18

- Every assistant keeps its windows across a limit reset: Cursor's new Enterprise summary, the Settings ring pickers, Claude's status line after a reset, Codex's snapshot fallback and Copilot Free.

## [0.4.2](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.2) — 2026-09-17

- The Cost card no longer grows past the panel's right edge when the range changes, and the panel's own SwiftUI controls no longer swallow their first click.

## [0.4.1](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.1) — 2026-09-14

- Give the usage dashboard a tab in Settings, and draw a nearly-full ring solid again.

## [0.4.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.4.0) — 2026-09-14

- Add a usage dashboard, and keep full rings in their assistant's colour.

## [0.3.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.3.0) — 2026-09-08

- Give Settings a sidebar instead of thirteen stacked sections.

## [0.2.4](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.2.4) — 2026-09-06

- Tell you when a session is blocked, whatever is in front, and ration the waiting banner to one a session every ten minutes.

## [0.2.3](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.2.3) — 2026-09-05

- Keep the app's own windows out from under the panel, and repair a stale Accessibility grant.

## [0.2.2](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.2.2) — 2026-09-05

- The first build whose entitlement is actually granted.

## [0.2.1](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.2.1) — 2026-09-05

- Stop claiming an entitlement macOS will not let the app launch with.

## [0.2.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.2.0) — 2026-09-05

- Let the readouts stay over a full-screen app, per app and on the spot.

## [0.1.0](https://github.com/Amir-Hackett/notchmeter/releases/tag/v0.1.0) — 2026-09-05

- The first release.
