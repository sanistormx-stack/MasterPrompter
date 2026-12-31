# Master Prompter

Master Prompter is a small Windows prompt composer. Write a rough request, choose a category, and let a connected AI model turn it into a clearer prompt. The result stays in the editor until you choose to use it.

## Download and start

1. Open the [latest release](https://github.com/sanistormx-stack/MasterPrompter/releases/latest).
2. Download `MasterPrompter-v3.0.0.exe` and save it in a folder you can write to.
3. Double-click the downloaded file.

No separate build, installer, or PowerShell module is needed. The app requires Windows 10 or 11. On first launch, follow the app's **Add Model** steps and enter your provider's API key. The key is encrypted locally with Windows DPAPI. Ollama can be used without a cloud API key when an Ollama service is available on your PC.

This release is not code-signed, so Windows may show a publisher or SmartScreen warning when you first run it. You can also review the source code in this repository.

## Run from source or build (optional)

If you prefer to run the PowerShell source, clone or download this repository and double-click `Launch-MasterPrompter.vbs`. To build the executable yourself, open PowerShell in the repository folder and run:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\Build-Exe.ps1
```

The build script installs the `ps2exe` PowerShell module for the current user if it is not already installed, so building needs an internet connection the first time. Running the source version does not.

## Requirements

- Windows 10 or 11
- Windows PowerShell 5.1 (included with Windows)
- An internet connection and an API key for a cloud provider, or a locally running Ollama service

## Features

- Starter and custom categories with intent hints and snippets
- Providers including Groq, Gemini, OpenRouter, OpenAI, Anthropic, Cohere, and Ollama
- Per-model settings and connection checks
- Local draft saving, always-on-top mode, and the `Ctrl+Alt+P` show/hide hotkey

## Interface updates

The window is small by default. **Hide** slides it to the nearest side of the screen, where a blue tab stays visible. Click the tab, or press `Ctrl+Alt+P`, to bring it back. Drag the tab to move it up or down the edge; the **Pin** under it locks it in place (green) or unlocks it (red). **Assist** opens the suggestions.

The WPF desktop interface now has a more compact navy and indigo layout, rounded controls, and animated hover and press feedback. The decorative “Prompt Studio” label is removed. The prompt editor uses eased scrolling, and the Assist panel fades and scales as it opens or closes.

The main action shows a `Processing...` state while a rewrite is running. **Rephrase** gives a separate action that asks the connected model to preserve the draft's meaning and wording while improving clarity; when the goal is ambiguous, the prompt tells the model to ask one short clarification question. The text editor retains its caret and selection after a result is inserted. The **From other app** buttons work on text in another program (see below). A short green pulse around the text shows that a result is ready. **Clear** clears the text straight away, and Undo restores it. Redo reapplies an undone change.

These are native Windows Presentation Foundation (WPF) controls in the existing PowerShell app. No web files or new dependencies are required.

### Theme and colors

The gear opens the settings menu. **Theme** switches between twelve ready-made themes with one click. **Theme and colors** shows them as colored buttons, grouped into dark and light. Your choice is saved.

To color single parts, open **Theme and colors** and choose **Custom**. Press **Click a part of the window**, click the part, then use the wheel, a hex code or RGB values. **Custom** also switches your own colors back on after you try another theme. The settings and category dialogs keep their dark look.

The same menu holds models and API keys, categories, always-on-top, suggestions and snow.

On first launch, the `.exe` asks once whether to pin it to the taskbar. If you choose Yes, it adds a Start menu shortcut and Windows asks you to confirm. If Windows does not allow it, Master Prompter shows how to pin it yourself.

### Text from another app

1. In the other program, type or select your text.
2. In Master Prompter, in the **From other app** row, choose **Rephrase** for a light rewording or **Master Prompt** for the full rewrite with your chosen category. Hover over a button first to see which program it will use.
3. Choose **Copy Back to App** to replace the original text with the result. Nothing is sent in the other program; you still press Send there.

Master Prompter uses the program you used last. Selected text comes first. Otherwise it uses the text box that has text in it, and asks you which one if there are several. The text goes to your connected model.

**Copy Back to App** only replaces the text it took. If that text has changed since, it leaves it alone and tells you. Formatting such as bold text is not kept.

If a program does not let its text be read directly, Master Prompter copies the selection. Copying and Copy Back both use the clipboard for a moment and then restore it. Master Prompter skips password fields, looks at other programs only when you use these buttons, and never copies from terminals. Programs running as administrator cannot be read.

### Manual interaction check

Run the app and check the following:

1. Type a multiline draft and scroll inside the editor with the mouse wheel; the editor should ease toward the new position.
2. Move the pointer over the footer buttons and press one to see the hover and pressed states.
3. Choose **Clear**, then check that Undo restores the text and Redo clears it again.
4. Choose **Rephrase** with a connected provider and verify the busy indicator, updated text, and Undo. For an ambiguous draft, the model may return a clarification question in the editor.
5. Type text in another program, choose **Master Prompt** in the **From other app** row, then **Copy Back to App**. Check that the text is replaced, and that one Undo brings back your previous draft.
6. Choose **Master Prompter** to check the same busy feedback on the normal enhance flow.

The generated preview executable is named `MasterPrompter-preview.exe` so it can be opened beside the existing release executable. The GitHub release remains unchanged until a new version is published.

## Local files and privacy

The app creates `config.json`, `draft.txt`, and `error.log` beside the program. These files are specific to your computer and are excluded from Git. `config.json` contains locally encrypted API keys; DPAPI-encrypted keys only work for the same Windows account on the same PC. Add a provider key inside the app rather than putting it in a file or committing it to GitHub.

`categories.json` contains the starter categories shipped with the app. You can edit and manage categories in the app; custom category changes are saved in that file.

## Project files

- `MasterPrompter.ps1` — application source
- `Launch-MasterPrompter.vbs` — quiet launcher
- `Build-Exe.ps1` — optional executable build
- `Create-DesktopShortcut.ps1` — optional desktop shortcut helper
- `categories.json` — starter categories
- `MasterPrompter.ico` — application icon
- `tests/Test-App.ps1` — automated checks, also run on every pull request

## License

This project is released under the [MIT License](LICENSE).
