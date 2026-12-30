# Master Prompter

Master Prompter is a small Windows prompt composer. Write a rough request, choose a category, and let a connected AI model turn it into a clearer prompt. The result stays in the editor until you choose to use it.

## Start in two steps

1. Download or clone this repository to a folder you can write to.
2. Double-click `Launch-MasterPrompter.vbs`.

No installer or extra PowerShell modules are needed to run the source version. The app requires Windows 10 or 11 and the built-in Windows PowerShell 5.1. On first launch, follow the app's **Add Model** steps and enter your provider's API key. The key is encrypted locally with Windows DPAPI. Ollama can be used without a cloud API key when an Ollama service is available on your PC.

If Windows shows a downloaded-file warning, review the source and use the Windows file properties to unblock the files before launching.

## Build an executable (optional)

The source version is the simplest way to run the app. To create `MasterPrompter.exe`, open PowerShell in this folder and run:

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
