# ctrl

Control and manage your Mac, or a macOS VM, with just your voice.

Hold Control and say what you want, or turn on Live mode and just talk. ctrl (pronounced "control") is an agent with its own hands: it opens apps,
clicks, types, reads the screen, runs shell commands, keeps an eye on things in the background, and gives engineering work to a coding agent. It says
little. If you can see that something is done, it doesn't tell you.

It works with a model that you choose, on your own hardware or from a cloud provider.

> [!WARNING]
> **ctrl is experimental, and it acts without asking.** It can read and use every app on the machine it controls, and run shell commands there
> as you. It never asks "are you sure?". A mistake by the model, or a web page or message written to mislead it, can delete files, send
> messages or give away what is on the screen. There are [some limits](#what-holds-it-back), but they are there to prevent accidents and won't
> stop an attacker. Give it a VM or a spare Mac, with only the accounts and files you would trust it with.

## How it fits together

ctrl comes as two apps:

- **Ctrl** runs on the Mac you talk to. It has the microphone, the speaker, the shortcuts and the settings, and it can't see or control other apps.
- **Ctrl Core** runs on the machine that ctrl works on. It has the agent, its memory and the connection to the model. It has no microphone.

The two talk over an encrypted connection, which you set up once with a pairing code. They can share one Mac, which is where ctrl started, or run
on two machines, such as a Mac and a VM on it.

## What you need

- macOS 26 or later on Apple silicon, on each machine
- Xcode or its command line tools, with Swift 6.2 or later, to build it
- A model that can see pictures and call tools, on a server that speaks the OpenAI chat completions API or the Anthropic messages API

ctrl was developed with models running at home, mostly Mistral 5 Nano, on [sfnx](https://github.com/johnfink8/sfnx). The settings also have presets
for Ollama, LM Studio, OpenAI, Anthropic, OpenRouter and Gemini.

## Install

There is no download yet, so build both apps from the same commit:

```bash
git clone https://github.com/johnfink8/ctrl.git
cd ctrl
scripts/build-app.sh release app
scripts/build-app.sh release core
```

That makes `.build/Ctrl.app` and `.build/Ctrl Core.app`.

1. **On the machine ctrl should work on,** copy `Ctrl Core.app` to `/Applications` and open it. Use a shared folder or `scp`, because macOS blocks
   apps like this one that arrive by browser or AirDrop. Grant Accessibility and Screen Recording in the window that opens. It also shows an
   address and a pairing code, which lasts 10 minutes. **Pair a Client…** makes a new one.
2. **On the Mac you talk to,** open `Ctrl.app` and allow the microphone. In **Settings > Server**, enter the address and the code.
3. In the same place, choose your model server and model, and add an API key if it needs one.

Ctrl Core opens at login from then on. You can turn that off in **Settings > Server**.

If clicks land in the wrong place, change **Visual Coordinates** in the same settings. Some models give positions from 0 to 1000 and others in
pixels.

### If you build it again

macOS forgets the permissions you gave ctrl after every new build, unless both builds are signed with the same certificate. You can make one for free,
without an Apple developer account: open Keychain Access, choose **Keychain Access > Certificate Assistant > Create a Certificate…**, call it
`Ctrl Dev Signing`, and set the certificate type to **Code Signing**. The build script finds it by that name. If Xcode has already made you an Apple
Development certificate, the script uses that for as long as it is valid, and there is nothing to do.

## Use

There are two ways to talk to ctrl:

- **Hold Control** on its own, wait for the chime, say what you want, and let go.
- **Live mode** listens all the time, so you just talk. A short pause ends what you are saying, and you can talk over ctrl to interrupt it. The model
  decides whether you meant ctrl, and should ignore the TV or a conversation with someone else. To turn it on, choose **Toggle Live Listening** in the
  menu bar. Say "pause control" and "resume control" to take a break, or "mute control" to turn it off. Pausing and muting also stop the current task.
  Those phrases and "stop" always work, whoever says them.

| | |
|---|---|
| Type instead | Option-Space |
| Stop the voice and close the answer | Esc |
| Stop the current task | Say "stop" |
| Stop all of its work, also in the background, and turn off Live mode | Esc twice |
| Take over | Click, scroll or type on the machine ctrl is working on |

You can use other keys than Control and Option-Space, and change how long a pause Live mode waits for, in **Settings > Interaction & Voice**.

There is one conversation, and it goes on across restarts. When it gets too long, ctrl writes the oldest part down in a journal. It also keeps notes on
your apps and preferences as Markdown files in `~/.ctrl/skills`, which you can read and edit. Ask it to "learn" an app and it will write one.

## Where your data goes

- **The model server** gets everything ctrl works with: what you say, screenshots, the text in windows, and the output of commands. In Live mode
  that includes whatever it hears people say nearby. If the server belongs to a cloud provider, all of that goes to them.
- **Speech** is recognised by macOS on the Mac you talk to, and ctrl's voice is made by a small model inside Ctrl Core. You can choose a server for
  either one instead.
- **History, journal and settings** stay on your own machines. Ctrl Core's are in `~/Library/Application Support/ctrl`, `~/.ctrl` and
  `~/Library/Logs/ctrl`. API keys are in the macOS Keychain.

## What holds it back

- Text in password fields is hidden from it.
- It refuses the shortcuts and shell commands that lock the screen, log out, restart or shut down. The same items in the Apple menu are not
  blocked.
- It refuses shell commands that would delete your home folder, erase a disk or read passwords from the Keychain, when it recognises them. It is
  known to miss some, mostly in longer scripts, so don't rely on this.
- It refuses some web addresses that look as if they carry something private away.
- Its shell commands can't change ctrl's own settings, history or skills.

Everything else is allowed, including the network and every other file you can write to.

## Development

```bash
swift test
```

`swift run ctrl --help` lists the command line tools for checking a model server, seeing what ctrl sees, and going through past requests.

The prompts are in [`prompts`](prompts), the built-in skills in [`skills`](skills), and the voice in [`speech`](speech).

## Contributing

This is a personal project, and I'm not looking for contributions. The licence lets you fork it and make it your own.

## Licence

[Apache License 2.0](LICENSE). ctrl includes work by others, listed in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
