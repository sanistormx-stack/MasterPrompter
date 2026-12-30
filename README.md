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

## License

This project is released under the [MIT License](LICENSE).
