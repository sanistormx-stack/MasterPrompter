# Master Prompter v3 - Release-ready intent-driven AI prompt composer for Windows
# PowerShell 5.1 + WPF (zero external dependencies)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure TLS 1.2 for HTTPS API calls on Windows PowerShell 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Security
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

# Single instance guard
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\MasterPrompter_Composer_v3')
if (-not $script:Mutex.WaitOne(0, $false)) {
    [System.Windows.Forms.MessageBox]::Show(
        'Master Prompter is already running (check your system tray or press Ctrl+Alt+P).',
        'Master Prompter',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information
    ) | Out-Null
    exit 0
}

# Minimal Win32 helper for global hotkey (pure C# 5 for PowerShell 5.1)
$win32Code = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace MasterPrompterNative {
    public static class Win32 {
        public const uint MOD_ALT = 0x0001;
        public const uint MOD_CONTROL = 0x0002;
        public const uint MOD_NOREPEAT = 0x4000;
        public const uint VK_P = 0x50;
        public const int WM_HOTKEY = 0x0312;

        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        public static extern uint GetClipboardSequenceNumber();

        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

        private delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumProc callback, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern int GetWindowLong(IntPtr hWnd, int index);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int max);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassName(IntPtr hWnd, StringBuilder text, int max);

        [DllImport("dwmapi.dll")]
        private static extern int DwmGetWindowAttribute(IntPtr hWnd, int attribute, out int value, int size);

        public static string WindowTitle(IntPtr hWnd) {
            StringBuilder sb = new StringBuilder(256);
            GetWindowText(hWnd, sb, sb.Capacity);
            return sb.ToString();
        }

        public static string WindowClass(IntPtr hWnd) {
            StringBuilder sb = new StringBuilder(256);
            GetClassName(hWnd, sb, sb.Capacity);
            return sb.ToString();
        }

        // Hue 0-360, saturation and brightness 0-1
        public static byte[] HsvToRgb(double h, double s, double v) {
            double[] rgb = new double[3];
            for (int i = 0; i < 3; i++) {
                double k = (new double[] { 5, 3, 1 }[i] + h / 60) % 6;
                rgb[i] = v - v * s * Math.Max(0, Math.Min(Math.Min(k, 4 - k), 1));
            }
            return new byte[] { (byte)Math.Round(rgb[0] * 255), (byte)Math.Round(rgb[1] * 255), (byte)Math.Round(rgb[2] * 255) };
        }

        public static double[] RgbToHsv(byte red, byte green, byte blue) {
            double r = red / 255.0, g = green / 255.0, b = blue / 255.0;
            double max = Math.Max(r, Math.Max(g, b)), d = max - Math.Min(r, Math.Min(g, b));
            double h = d == 0 ? 0 : max == r ? ((g - b) / d + 6) % 6 : max == g ? (b - r) / d + 2 : (r - g) / d + 4;
            return new double[] { h * 60, max == 0 ? 0 : d / max, max };
        }

        // Pixels of the colour wheel: angle is hue, distance from the middle is saturation
        public static byte[] ColorWheel(int size) {
            byte[] px = new byte[size * size * 4];
            double c = size / 2.0;
            for (int y = 0; y < size; y++) for (int x = 0; x < size; x++) {
                double dx = x + 0.5 - c, dy = y + 0.5 - c, dist = Math.Sqrt(dx * dx + dy * dy);
                if (dist > c) continue;
                byte[] rgb = HsvToRgb((Math.Atan2(dy, dx) * 180 / Math.PI + 360) % 360, dist / c, 1);
                int i = (y * size + x) * 4;
                px[i] = rgb[2]; px[i + 1] = rgb[1]; px[i + 2] = rgb[0];
                px[i + 3] = (byte)(255 * Math.Min(1, c - dist));
            }
            return px;
        }

        // Windows lists windows front to back, so the first match is the app used last.
        // Always-on-top windows only count when nothing else is open.
        public static IntPtr FindSourceWindow(uint ownPid) {
            const int GWL_EXSTYLE = -20, WS_EX_TOPMOST = 0x8, WS_EX_TOOLWINDOW = 0x80, WS_EX_NOACTIVATE = 0x8000000, DWMWA_CLOAKED = 14;
            IntPtr normal = IntPtr.Zero, topmost = IntPtr.Zero;
            EnumWindows(delegate(IntPtr h, IntPtr l) {
                uint pid;
                GetWindowThreadProcessId(h, out pid);
                if (pid == ownPid || !IsWindowVisible(h) || IsIconic(h)) return true;
                int style = GetWindowLong(h, GWL_EXSTYLE);
                if ((style & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) != 0) return true;
                int cloaked;
                if (DwmGetWindowAttribute(h, DWMWA_CLOAKED, out cloaked, 4) == 0 && cloaked != 0) return true;
                if (WindowTitle(h).Length == 0 || WindowClass(h) == "Progman") return true;
                if ((style & WS_EX_TOPMOST) != 0) {
                    if (topmost == IntPtr.Zero) topmost = h;
                    return true;
                }
                normal = h;
                return false;
            }, IntPtr.Zero);
            return normal != IntPtr.Zero ? normal : topmost;
        }
    }
}
'@

if (-not ([System.Management.Automation.PSTypeName]'MasterPrompterNative.Win32').Type) {
    Add-Type -TypeDefinition $win32Code -Language CSharp
}

# Paths (ps2exe-safe under Set-StrictMode -Version Latest)
if ($MyInvocation.MyCommand -and $MyInvocation.MyCommand.PSObject.Properties['Path'] -and $MyInvocation.MyCommand.Path) {
    $script:AppDir = Split-Path -Parent $MyInvocation.MyCommand.Path
} elseif ($PSScriptRoot) {
    $script:AppDir = $PSScriptRoot
} else {
    $script:AppDir = Split-Path -Parent ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
}
$script:ConfigPath = Join-Path $script:AppDir 'config.json'
$script:CategoriesPath = Join-Path $script:AppDir 'categories.json'
$script:DraftPath = Join-Path $script:AppDir 'draft.txt'
$script:ErrorLogPath = Join-Path $script:AppDir 'error.log'
$script:IconPath = Join-Path $script:AppDir 'MasterPrompter.ico'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Runtime state
$script:MainHwnd = [IntPtr]::Zero
$script:UndoStack = New-Object System.Collections.Generic.Stack[string]
$script:RedoStack = New-Object System.Collections.Generic.Stack[string]
$script:IsBusy = $false
$script:CurrentJob = $null
$script:CurrentRunspace = $null
$script:StatusResetTimer = $null
$script:DraftSaveTimer = $null
$script:HotKeyId = 9003
$script:SuppressCategoryChange = $false
$script:SuppressModelChange = $false
$script:AssistVisible = $true
$script:SnowEnabled = $false
$script:SnowTimer = $null
$script:SnowFlakes = New-Object System.Collections.Generic.List[object]
$script:SnowRng = New-Object System.Random
$script:SnowPhase = 0.0
$script:BootWarning = ''
$script:Started = $false
$script:PromptScrollViewer = $null
$script:PromptScrollTarget = 0.0
$script:PromptScrollTimer = $null
$script:AssistHideTimer = $null
$script:EnhanceMode = 'enhance'
$script:EnhanceCaretIndex = 0
$script:EnhanceSelectionStart = 0
$script:EnhanceSelectionLength = 0
$script:ExternalSourceApp = ''
$script:ExternalTarget = $null
$script:ExternalChoice = $null
$script:SideState = 'open'
$script:SideReturn = $null
$script:SlideStep = $null
$script:TabDrag = $null
$script:ThemeUI = $null
$script:PickMode = $false
$script:SettingsMenu = $null
$script:PinTask = $null

# Active modal UI registries (kept on $script: so PS 5.1 event handlers never lose scope)
$script:ModelModalUI = $null
$script:CategoryModalUI = $null
$script:ManageCatUI = $null
$script:ManageModelsUI = $null

# Provider catalog
$script:Providers = [ordered]@{
    groq = @{
        Label        = 'Groq (Free)'
        Short        = 'Groq'
        DefaultModel = 'openai/gpt-oss-120b'
        KeyUrl       = 'https://console.groq.com/keys'
        KeyPrefix    = 'gsk_'
        KeyHint      = "Groq keys start with 'gsk_'."
        NeedsKey     = $true
        Presets      = @('openai/gpt-oss-120b', 'openai/gpt-oss-20b', 'qwen/qwen3.8-27b')
    }
    gemini = @{
        Label        = 'Gemini (Free)'
        Short        = 'Gemini'
        DefaultModel = 'gemini-3.8-flash'
        KeyUrl       = 'https://aistudio.google.com/apikey'
        KeyPrefix    = ''
        KeyHint      = 'Paste the full API key from Google AI Studio.'
        NeedsKey     = $true
        Presets      = @('gemini-3.8-flash', 'gemini-3.6-flash', 'gemini-3.5-flash-lite', 'gemini-4-hydrogen')
    }
    openrouter = @{
        Label        = 'OpenRouter (Free)'
        Short        = 'OpenRouter'
        DefaultModel = 'openrouter/free'
        KeyUrl       = 'https://openrouter.ai/keys'
        KeyPrefix    = 'sk-or-'
        KeyHint      = "OpenRouter keys start with 'sk-or-'."
        NeedsKey     = $true
        Presets      = @('openrouter/free')
    }
    openai = @{
        Label        = 'OpenAI'
        Short        = 'OpenAI'
        DefaultModel = 'gpt-6-luna'
        KeyUrl       = 'https://platform.openai.com/api-keys'
        KeyPrefix    = 'sk-'
        KeyHint      = "OpenAI keys start with 'sk-'."
        NeedsKey     = $true
        Presets      = @('gpt-6-luna')
    }
    anthropic = @{
        Label        = 'Anthropic'
        Short        = 'Anthropic'
        DefaultModel = 'claude-sonnet-5-6'
        KeyUrl       = 'https://console.anthropic.com/settings/keys'
        KeyPrefix    = 'sk-ant-'
        KeyHint      = "Anthropic keys start with 'sk-ant-'."
        NeedsKey     = $true
        Presets      = @('claude-sonnet-5-6', 'claude-opus-5-6', 'claude-haiku-5-5')
    }
    cohere = @{
        Label        = 'Cohere'
        Short        = 'Cohere'
        DefaultModel = 'command-a-03-2025'
        KeyUrl       = 'https://dashboard.cohere.com/api-keys'
        KeyPrefix    = ''
        KeyHint      = 'Paste the full API key from Cohere Dashboard.'
        NeedsKey     = $true
        Presets      = @('command-a-03-2025', 'command-r-plus-08-2024')
    }
    ollama = @{
        Label        = 'Ollama (Local — no key)'
        Short        = 'Local'
        DefaultModel = 'qwen2.5:14b'
        KeyUrl       = 'https://ollama.com'
        KeyPrefix    = ''
        KeyHint      = 'No API key required.'
        NeedsKey     = $false
        Presets      = @('qwen2.5:14b', 'gemma3:12b', 'llama3.1:8b')
    }
}

# DPAPI key protection (bound to current Windows user account)
function Protect-ApiKey {
    param([string]$Plain)
    if ([string]::IsNullOrWhiteSpace($Plain)) { return '' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Plain)
    $enc = [System.Security.Cryptography.ProtectedData]::Protect(
        $bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser
    )
    return 'dpapi:' + [Convert]::ToBase64String($enc)
}

function Unprotect-ApiKey {
    param([string]$Stored)
    if ([string]::IsNullOrWhiteSpace($Stored)) { return [pscustomobject]@{ Ok = $false; Key = ''; Corrupt = $false } }
    if ($Stored.StartsWith('dpapi:')) {
        try {
            $enc = [Convert]::FromBase64String($Stored.Substring(6))
            $dec = [System.Security.Cryptography.ProtectedData]::Unprotect(
                $enc, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser
            )
            return [pscustomobject]@{ Ok = $true; Key = [System.Text.Encoding]::UTF8.GetString($dec); Corrupt = $false }
        } catch {
            return [pscustomobject]@{ Ok = $false; Key = ''; Corrupt = $true }
        }
    }
    return [pscustomobject]@{ Ok = $true; Key = $Stored; Corrupt = $false }
}

function Format-ShortModelName {
    param([string]$ModelId)
    if (-not $ModelId) { return 'default' }
    $short = ($ModelId -split '/')[-1]
    if ($short.Length -gt 24) { return $short.Substring(0, 23) + '…' }
    return $short
}

function New-SlugId {
    param([string]$Text)
    $slug = ($Text.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if (-not $slug) { $slug = 'custom-' + [Guid]::NewGuid().ToString('N').Substring(0, 6) }
    return $slug
}

function Get-DefaultCategoriesData {
    $now = (Get-Date).ToUniversalTime().ToString('o')
    return [ordered]@{
        version = 3
        baseSystemPrompt = "You are Master Prompter, an expert intent-driven prompt engineer.`n`nPROCESS (think silently before writing):`n1. Analyze the user's underlying goal, audience, and situation from the draft and active category.`n2. Identify what important context, constraints, edge cases, or success criteria are implied or missing.`n3. Rewrite the draft into a crisp, detailed, directly usable prompt tailored to that exact goal.`n`nSTRICT RULES:`n1. Output ONLY the rewritten prompt text. No preamble, no wrapping quotes, no outer code fences, no commentary.`n2. Match the EXACT language of the user's draft.`n3. Keep every specific detail intact (file names, IDs, branches, URLs, numbers, names).`n4. NEVER invent fake facts, fake file paths, fake measurements, or fake repro steps.`n5. Do NOT answer or execute the prompt yourself. ONLY rewrite it."
        categories = @(
            [ordered]@{
                id = 'auto'; name = 'Auto'; isStarter = $true
                description = 'Detects your goal automatically and picks the cleanest prompt structure.'
                instruction = 'Identify the user goal and apply the cleanest structure with goal, context, constraints, and expected output format.'
                intentQuestions = @("What does 'done' look like?", 'Any constraints or things NOT to change?', 'Brainstorm first or build?')
                templates = @(
                    [ordered]@{ label = "Don't build yet"; text = 'Do not edit files or write final code yet — explain options first.' },
                    [ordered]@{ label = 'Keep it concise'; text = 'Keep the answer concise, practical, and easy to skim.' }
                )
                createdAt = $now; updatedAt = $now
            },
            [ordered]@{
                id = 'kickstart'; name = 'Kickstart'; isStarter = $true
                description = 'Tailored for KICKSTART (Roblox motorbike physics game, Rojo + GitHub + TEAM.md).'
                instruction = 'Rewrite as a sharp task brief for KICKSTART (Roblox motorbike physics game, Rojo + GitHub, TEAM.md, Claude-S/Claude-A). Structure: Goal, Context, Expected Behavior, Constraints, Verification.'
                intentQuestions = @('Which bike or mode (SurronLBX, CRV450, Rookie50, on-foot)?', 'PC, mobile, or both?', 'Physics fix, visual tweak, or new feature?')
                templates = @(
                    [ordered]@{ label = 'TEAM.md safety'; text = "Follow CLAUDE.md: check TEAM.md first, work on a separate branch, and don't touch files claimed by the other Claude." },
                    [ordered]@{ label = 'Verify in Studio'; text = 'Run check.sh and list exact steps for me to test this in Roblox Studio.' }
                )
                createdAt = $now; updatedAt = $now
            },
            [ordered]@{
                id = 'tool-plugin'; name = 'Tool/Plugin'; isStarter = $true
                description = 'Design personal helper buttons, scripts, plugins, or automations.'
                instruction = 'Rewrite as a crisp tool/plugin design prompt covering annoyance, trigger->action->result flow, manual vs automatic, safety rails, constraints, and tiny v1.'
                intentQuestions = @('How should you trigger it (button, hotkey, command)?', 'What should it never do automatically?', 'Smallest working v1?')
                templates = @(
                    [ordered]@{ label = 'Zero extra installs'; text = 'Keep v1 self-contained with zero unnecessary external dependencies.' },
                    [ordered]@{ label = 'Safe & undoable'; text = 'Include an Undo option and never send or delete anything without confirmation.' }
                )
                createdAt = $now; updatedAt = $now
            },
            [ordered]@{
                id = 'brainstorm'; name = 'Brainstorm'; isStarter = $true
                description = 'Explore creative options and trade-offs before building.'
                instruction = 'Rewrite as a structured brainstorming prompt asking for 3-5 distinct options, pros/cons, trade-offs, and a recommended first step. Do not build yet.'
                intentQuestions = @('Top constraint (time, cost, simplicity)?', 'Wild ideas too or practical only?', 'Who is this for?')
                templates = @(
                    [ordered]@{ label = 'Compare 3 options'; text = 'Give me 3 distinct options (simple, balanced, ambitious) with clear pros/cons and a recommendation.' },
                    [ordered]@{ label = 'Ideas only'; text = 'Brainstorm only — do not create files or start implementing yet.' }
                )
                createdAt = $now; updatedAt = $now
            },
            [ordered]@{
                id = 'bug-report'; name = 'Bug Report'; isStarter = $true
                description = 'Turn a quick complaint into a crisp debugging and minimal-fix prompt.'
                instruction = 'Rewrite as a systematic debugging prompt: Symptom, Repro steps (no invented facts), Expected behavior, Scope (minimal fix), Verification.'
                intentQuestions = @('Exact steps that trigger it?', 'Expected behavior?', 'Error message or screenshot?')
                templates = @(
                    [ordered]@{ label = 'Root cause first'; text = 'Find and explain the root cause before changing unrelated code.' },
                    [ordered]@{ label = 'Minimal fix'; text = "Make the smallest safe fix possible and verify it doesn't break existing behavior." }
                )
                createdAt = $now; updatedAt = $now
            },
            [ordered]@{
                id = 'general'; name = 'General'; isStarter = $true
                description = 'Cleanly sharpen any everyday prompt with clarity and output format.'
                instruction = 'Rewrite to be clearer, more specific, and easier for an AI to answer well. Add tone/depth/format constraints naturally.'
                intentQuestions = @('Who is the audience?', 'Short summary or deep step-by-step?', 'Preferred format (bullets, plain text, table)?')
                templates = @(
                    [ordered]@{ label = 'Plain text output'; text = 'Deliver the answer in plain text without code blocks.' },
                    [ordered]@{ label = 'Step-by-step'; text = 'Walk me through this step by step with concrete examples.' }
                )
                createdAt = $now; updatedAt = $now
            }
        )
    }
}

# Writes a new file first and then swaps it in, so a crash or full disk cannot leave half a file
function Save-TextFile {
    param([string]$Path, [string]$Text)
    try {
        [System.IO.File]::WriteAllText("$Path.tmp", $Text, $script:Utf8NoBom)
        if (Test-Path $Path) { [System.IO.File]::Replace("$Path.tmp", $Path, [NullString]::Value) }
        else { [System.IO.File]::Move("$Path.tmp", $Path) }
    } catch {
        $script:BootWarning = "Could not save $(Split-Path -Leaf $Path). Is the app folder write-protected?"
        if ($script:Started) { Set-Status -Text $script:BootWarning -Tone 'warn' -ResetAfterMs 6000 }
    }
}

function Save-Categories { Save-TextFile $script:CategoriesPath ($script:CategoriesData | ConvertTo-Json -Depth 10) }

function Load-Categories {
    if (Test-Path $script:CategoriesPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($script:CategoriesPath, [System.Text.Encoding]::UTF8)
            $obj = $raw | ConvertFrom-Json
            if ($obj -and $obj.PSObject.Properties['categories'] -and @($obj.categories).Count -gt 0) {
                $cats = New-Object System.Collections.Generic.List[object]
                foreach ($c in @($obj.categories)) {
                    $qs = New-Object System.Collections.Generic.List[string]
                    if ($c.PSObject.Properties['intentQuestions'] -and $c.intentQuestions) {
                        foreach ($q in @($c.intentQuestions)) { if ($q) { $qs.Add([string]$q) } }
                    }
                    $tpls = New-Object System.Collections.Generic.List[object]
                    if ($c.PSObject.Properties['templates'] -and $c.templates) {
                        foreach ($tp in @($c.templates)) {
                            if ($tp -and $tp.PSObject.Properties['label'] -and $tp.PSObject.Properties['text']) {
                                $tpls.Add([ordered]@{ label = [string]$tp.label; text = [string]$tp.text })
                            }
                        }
                    }
                    $cats.Add([ordered]@{
                        id              = [string]$c.id
                        name            = [string]$c.name
                        isStarter       = if ($c.PSObject.Properties['isStarter']) { [bool]$c.isStarter } else { $false }
                        description     = if ($c.PSObject.Properties['description']) { [string]$c.description } else { '' }
                        instruction     = [string]$c.instruction
                        intentQuestions = $qs.ToArray()
                        templates       = $tpls.ToArray()
                        createdAt       = if ($c.PSObject.Properties['createdAt'] -and $c.createdAt) { [string]$c.createdAt } else { (Get-Date).ToUniversalTime().ToString('o') }
                        updatedAt       = if ($c.PSObject.Properties['updatedAt'] -and $c.updatedAt) { [string]$c.updatedAt } else { (Get-Date).ToUniversalTime().ToString('o') }
                    })
                }
                return [ordered]@{
                    version          = 3
                    baseSystemPrompt = if ($obj.PSObject.Properties['baseSystemPrompt'] -and $obj.baseSystemPrompt) { [string]$obj.baseSystemPrompt } else { (Get-DefaultCategoriesData).baseSystemPrompt }
                    categories       = $cats.ToArray()
                }
            }
        } catch {
            try { Copy-Item $script:CategoriesPath "$($script:CategoriesPath).bak" -Force } catch { }
            $script:BootWarning = 'categories.json was invalid (backed up to .bak); restored defaults.'
        }
    }
    $def = Get-DefaultCategoriesData
    $script:CategoriesData = $def
    Save-Categories
    return $def
}

# Theme colours, in this order for every theme
$script:ThemeKeys = 'Window', 'Panel', 'Button', 'Border', 'Text', 'Muted', 'Accent', 'Main', 'MainText', 'Copy', 'CopyText', 'Good', 'Bad'
$script:Themes = [ordered]@{
    Midnight = '#111621', '#131923', '#171D28', '#2B3547', '#EDF1FA', '#8C9BB8', '#A9B8FF', '#7186FF', '#FFFFFF', '#263A6B', '#FFFFFF', '#59D6A0', '#F87171'
    Graphite = '#17181B', '#1E1F23', '#26282D', '#3A3D45', '#F0F0F2', '#A0A4AE', '#D5D8E0', '#E6E8EC', '#17181B', '#3A3D45', '#FFFFFF', '#59D6A0', '#F87171'
    Forest   = '#0F1A16', '#13211C', '#182A23', '#2B463B', '#EAF5EF', '#8FB0A2', '#8FE0BC', '#28805B', '#FFFFFF', '#1D4A38', '#FFFFFF', '#59D6A0', '#F87171'
    Sunset   = '#1F1420', '#281A28', '#332133', '#523550', '#FBEFF4', '#C09DB3', '#FFB38A', '#C84667', '#FFFFFF', '#5A2B47', '#FFFFFF', '#59D6A0', '#FF8A80'
    Ocean    = '#0B1B26', '#0F2331', '#142C3D', '#25475E', '#E8F4FA', '#8AACC0', '#7FD4F5', '#0E7FA8', '#FFFFFF', '#12465F', '#FFFFFF', '#59D6A0', '#F98080'
    Lavender = '#1A1628', '#211C33', '#2A2440', '#453B66', '#F3EFFC', '#A99FC6', '#CDB8FF', '#7F5AD6', '#FFFFFF', '#40307A', '#FFFFFF', '#59D6A0', '#FF8A8A'
    Coffee   = '#1E1713', '#271E19', '#322721', '#523F34', '#F7EFE8', '#BBA593', '#F0C08A', '#A8622A', '#FFFFFF', '#5A3A22', '#FFFFFF', '#6FD6A0', '#FF8F80'
    Contrast = '#000000', '#000000', '#141414', '#8A8A8A', '#FFFFFF', '#D0D0D0', '#FFE45C', '#FFD60A', '#000000', '#FFFFFF', '#000000', '#5CF2A8', '#FF9A9A'
    Light    = '#F5F6FA', '#FFFFFF', '#FFFFFF', '#C9CFDC', '#1B2130', '#5A657A', '#4453C4', '#4453C4', '#FFFFFF', '#E1E5FB', '#2B378F', '#0B7A4B', '#C22F2F'
    Paper    = '#FAF5EA', '#FFFDF7', '#FFFDF7', '#DDD0B8', '#33291C', '#6F604B', '#96501A', '#96501A', '#FFFFFF', '#F3E1C8', '#6E3A10', '#1F7545', '#B93227'
    Mint     = '#EEF8F3', '#FFFFFF', '#FFFFFF', '#BEDACD', '#15302A', '#4C6B60', '#0A7558', '#0A7558', '#FFFFFF', '#D3EFE4', '#0A5641', '#0A7A4B', '#BE3030'
    Rose     = '#FCF1F4', '#FFFFFF', '#FFFFFF', '#E6C6D0', '#3A1A26', '#7A5563', '#B32E5C', '#B32E5C', '#FFFFFF', '#F9DCE5', '#861E43', '#17754A', '#B42626'
}

function Test-LightTheme {
    param([string]$Name)
    return ([System.Windows.Media.ColorConverter]::ConvertFromString($script:Themes[$Name][0]).G -gt 128)
}

function Get-DefaultConfig {
    return [ordered]@{
        version          = 3
        activeModelId    = $null
        activeCategoryId = 'auto'
        pinned           = $true
        assistVisible    = $false
        compactLayout    = $true
        tabPinned        = $false
        tabTop           = $null
        theme            = 'Midnight'
        customColorsOn   = $false
        customColors     = [ordered]@{}
        taskbarAsked     = $false
        snowEnabled      = $false
        window           = [ordered]@{
            left   = $null
            top    = $null
            width  = 460
            height = 380
        }
        models           = @()
    }
}

function Save-Config { Save-TextFile $script:ConfigPath ($script:Config | ConvertTo-Json -Depth 10) }

function Load-Config {
    $cfg = Get-DefaultConfig
    if (-not (Test-Path $script:ConfigPath)) { return $cfg }

    try {
        $raw = [System.IO.File]::ReadAllText($script:ConfigPath, [System.Text.Encoding]::UTF8)
        $loaded = $raw | ConvertFrom-Json

        # v3 config
        if ($loaded.PSObject.Properties['version'] -and [int]$loaded.version -eq 3) {
            if ($loaded.PSObject.Properties['activeModelId']) { $cfg.activeModelId = if ($loaded.activeModelId) { [string]$loaded.activeModelId } else { $null } }
            if ($loaded.PSObject.Properties['activeCategoryId'] -and $loaded.activeCategoryId) { $cfg.activeCategoryId = [string]$loaded.activeCategoryId }
            if ($loaded.PSObject.Properties['pinned'] -and $null -ne $loaded.pinned) { $cfg.pinned = [bool]$loaded.pinned }
            if ($loaded.PSObject.Properties['tabPinned']) { $cfg.tabPinned = [bool]$loaded.tabPinned }
            if ($loaded.PSObject.Properties['tabTop'] -and $null -ne $loaded.tabTop) { $cfg.tabTop = [double]$loaded.tabTop }
            if ($loaded.PSObject.Properties['theme'] -and $script:Themes.Contains([string]$loaded.theme)) { $cfg.theme = [string]$loaded.theme }
            if ($loaded.PSObject.Properties['customColorsOn']) { $cfg.customColorsOn = [bool]$loaded.customColorsOn }
            if ($loaded.PSObject.Properties['taskbarAsked']) { $cfg.taskbarAsked = [bool]$loaded.taskbarAsked }
            if ($loaded.PSObject.Properties['customColors'] -and $loaded.customColors) {
                foreach ($entry in $loaded.customColors.PSObject.Properties) {
                    if ([string]$entry.Value -match '^#[0-9A-Fa-f]{6}$') { $cfg.customColors[$entry.Name] = [string]$entry.Value }
                }
            }
            # Sizes saved before the compact layout are too large for it
            $isCompact = [bool]$loaded.PSObject.Properties['compactLayout']
            if ($isCompact -and $loaded.PSObject.Properties['assistVisible'] -and $null -ne $loaded.assistVisible) { $cfg.assistVisible = [bool]$loaded.assistVisible }
            if ($loaded.PSObject.Properties['snowEnabled'] -and $null -ne $loaded.snowEnabled) { $cfg.snowEnabled = [bool]$loaded.snowEnabled }
            if ($loaded.PSObject.Properties['window'] -and $loaded.window) {
                if ($loaded.window.PSObject.Properties['left'] -and $null -ne $loaded.window.left) { $cfg.window.left = [double]$loaded.window.left }
                if ($loaded.window.PSObject.Properties['top'] -and $null -ne $loaded.window.top) { $cfg.window.top = [double]$loaded.window.top }
                if ($isCompact -and $loaded.window.PSObject.Properties['width'] -and $null -ne $loaded.window.width) { $cfg.window.width = [double]$loaded.window.width }
                if ($isCompact -and $loaded.window.PSObject.Properties['height'] -and $null -ne $loaded.window.height) { $cfg.window.height = [double]$loaded.window.height }
            }
            $mlist = New-Object System.Collections.Generic.List[object]
            if ($loaded.PSObject.Properties['models'] -and $loaded.models) {
                foreach ($m in @($loaded.models)) {
                    if (-not $m -or -not $m.PSObject.Properties['provider'] -or -not $m.PSObject.Properties['modelName']) { continue }
                    if (-not $script:Providers.Contains([string]$m.provider)) { continue }
                    $temp = 0.35; $maxTok = 4096
                    if ($m.PSObject.Properties['settings'] -and $m.settings) {
                        if ($m.settings.PSObject.Properties['temperature'] -and $null -ne $m.settings.temperature) { $temp = [double]$m.settings.temperature }
                        if ($m.settings.PSObject.Properties['maxOutputTokens'] -and $null -ne $m.settings.maxOutputTokens) { $maxTok = [int]$m.settings.maxOutputTokens }
                    }
                    $mlist.Add([ordered]@{
                        id              = if ($m.PSObject.Properties['id'] -and $m.id) { [string]$m.id } else { "$($m.provider)::$($m.modelName)" }
                        provider        = [string]$m.provider
                        modelName       = [string]$m.modelName
                        displayName     = if ($m.PSObject.Properties['displayName'] -and $m.displayName) { [string]$m.displayName } else { "$([string]$m.provider) · $(Format-ShortModelName ([string]$m.modelName))" }
                        apiKeyEncrypted = if ($m.PSObject.Properties['apiKeyEncrypted']) { [string]$m.apiKeyEncrypted } else { '' }
                        baseUrl         = if ($m.PSObject.Properties['baseUrl'] -and $m.baseUrl) { [string]$m.baseUrl } else { $null }
                        settings        = [ordered]@{ temperature = $temp; maxOutputTokens = $maxTok }
                        lastTestedAt    = if ($m.PSObject.Properties['lastTestedAt'] -and $m.lastTestedAt) { [string]$m.lastTestedAt } else { $null }
                        createdAt       = if ($m.PSObject.Properties['createdAt'] -and $m.createdAt) { [string]$m.createdAt } else { (Get-Date).ToUniversalTime().ToString('o') }
                    })
                }
            }
            $cfg.models = $mlist.ToArray()
            return $cfg
        }

        # Seamless migration from v2 config.json -> v3
        try { Copy-Item $script:ConfigPath (Join-Path $script:AppDir 'config.v2.bak') -Force } catch { }
        if ($loaded.PSObject.Properties['pinned'] -and $null -ne $loaded.pinned) { $cfg.pinned = [bool]$loaded.pinned }
        if ($loaded.PSObject.Properties['barLeft'] -and $null -ne $loaded.barLeft) { $cfg.window.left = [double]$loaded.barLeft }
        if ($loaded.PSObject.Properties['barTop'] -and $null -ne $loaded.barTop) { $cfg.window.top = [double]$loaded.barTop }
        if ($loaded.PSObject.Properties['modeId'] -and $loaded.modeId) {
            $oldMode = [string]$loaded.modeId
            $modeMap = @{ 'auto' = 'auto'; 'kickstart' = 'kickstart'; 'plugin' = 'tool-plugin'; 'brainstorm' = 'brainstorm'; 'bug' = 'bug-report'; 'general' = 'general' }
            if ($modeMap.ContainsKey($oldMode)) { $cfg.activeCategoryId = $modeMap[$oldMode] }
        }
        $migrated = New-Object System.Collections.Generic.List[object]
        $now = (Get-Date).ToUniversalTime().ToString('o')
        $oldTemp = if ($loaded.PSObject.Properties['temperature'] -and $null -ne $loaded.temperature) { [double]$loaded.temperature } else { 0.35 }
        $oldProv = if ($loaded.PSObject.Properties['provider'] -and $loaded.provider) { [string]$loaded.provider } else { '' }
        if ($loaded.PSObject.Properties['keys'] -and $loaded.keys) {
            foreach ($pk in @('groq', 'gemini', 'openrouter')) {
                if ($loaded.keys.PSObject.Properties[$pk] -and $loaded.keys.$pk) {
                    $mName = $script:Providers[$pk].DefaultModel
                    if ($loaded.PSObject.Properties['models'] -and $loaded.models -and $loaded.models.PSObject.Properties[$pk] -and $loaded.models.$pk) {
                        $mName = [string]$loaded.models.$pk
                    }
                    $mid = "${pk}::${mName}"
                    $migrated.Add([ordered]@{
                        id              = $mid
                        provider        = $pk
                        modelName       = $mName
                        displayName     = "$($script:Providers[$pk].Short) · $(Format-ShortModelName $mName)"
                        apiKeyEncrypted = [string]$loaded.keys.$pk
                        baseUrl         = $null
                        settings        = [ordered]@{ temperature = $oldTemp; maxOutputTokens = 4096 }
                        lastTestedAt    = $null
                        createdAt       = $now
                    })
                    if ($pk -eq $oldProv -or -not $cfg.activeModelId) { $cfg.activeModelId = $mid }
                }
            }
        }
        $cfg.models = $migrated.ToArray()
        $script:Config = $cfg
        Save-Config
        if ($migrated.Count -gt 0) {
            $script:BootWarning = "Migrated $($migrated.Count) saved model(s) from v2."
        }
        return $cfg
    } catch {
        try { Copy-Item $script:ConfigPath "$($script:ConfigPath).bak" -Force } catch { }
        $script:BootWarning = 'config.json was invalid (backed up to .bak); started clean.'
        return $cfg
    }
}

function Get-ActiveModel {
    if (-not $script:Config.activeModelId) { return $null }
    foreach ($m in @($script:Config.models)) {
        if ($m.id -eq $script:Config.activeModelId) { return $m }
    }
    return $null
}

function Get-ActiveCategory {
    foreach ($c in @($script:CategoriesData.categories)) {
        if ($c.id -eq $script:Config.activeCategoryId) { return $c }
    }
    if (@($script:CategoriesData.categories).Count -gt 0) { return $script:CategoriesData.categories[0] }
    return $null
}

function Get-CategoryById {
    param([string]$CatId)
    foreach ($c in @($script:CategoriesData.categories)) {
        if ($c.id -eq $CatId) { return $c }
    }
    return $null
}

# Validate API key format per provider (never logs raw key)
function Test-ApiKeyFormat {
    param([string]$ProviderId, [string]$PlainKey)
    $meta = $script:Providers[$ProviderId]
    if (-not $meta.NeedsKey) { return [pscustomobject]@{ Ok = $true; Message = '' } }
    $k = $PlainKey.Trim()
    if (-not $k) {
        return [pscustomobject]@{ Ok = $false; Message = "Please paste an API key for $($meta.Short)." }
    }
    if ($k -match '\s') {
        return [pscustomobject]@{ Ok = $false; Message = 'API key cannot contain spaces or line breaks.' }
    }
    if ($meta.KeyPrefix -and -not $k.StartsWith($meta.KeyPrefix)) {
        return [pscustomobject]@{ Ok = $false; Message = "$($meta.KeyHint) Check that you copied the full key." }
    }
    if ($k.Length -lt 20) {
        return [pscustomobject]@{ Ok = $false; Message = 'API key looks too short. Copy the full key from the provider dashboard.' }
    }
    return [pscustomobject]@{ Ok = $true; Message = '' }
}

# Self-contained HTTP caller for background Runspace (supports all 7 providers)
$script:CallAiScript = {
    param(
        [string]$Provider,
        [string]$ApiKey,
        [string]$Model,
        [string]$BaseUrl,
        [double]$Temperature,
        [int]$MaxTokens,
        [string]$SystemPrompt,
        [string]$UserText,
        [string]$Task = "Work out the user's underlying goal silently, then rewrite and expand the draft prompt below. Output ONLY the improved prompt text, never your analysis."
    )

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    function Read-Utf8Stream($stream) {
        if ($null -eq $stream) { return '' }
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
    }

    function Friendly-HttpError([int]$statusCode, [string]$rawBody) {
        if ($statusCode -eq 401 -or $statusCode -eq 403) {
            return 'API key was rejected (unauthorized). Double-check or create a fresh key.'
        }
        if ($statusCode -eq 404) {
            return 'Model ID not found for this provider. It may have been retired. Open Settings, Models, Edit, then Fetch Models to choose another.'
        }
        if ($statusCode -eq 429) {
            return 'Rate limit reached on this key. Key looks valid — wait briefly and retry.'
        }
        if ($rawBody) {
            try {
                $errObj = $rawBody | ConvertFrom-Json
                if ($errObj.PSObject.Properties['error']) {
                    if ($errObj.error -is [string]) { return "API error ($statusCode): $($errObj.error)" }
                    if ($errObj.error -and $errObj.error.PSObject.Properties['message'] -and $errObj.error.message) {
                        return "API error ($statusCode): $($errObj.error.message)"
                    }
                }
                if ($errObj.PSObject.Properties['message'] -and $errObj.message) {
                    return "API error ($statusCode): $($errObj.message)"
                }
            } catch { }
        }
        return "API request failed (HTTP $statusCode)."
    }

    function Post-JsonUtf8([string]$url, [hashtable]$headers, [string]$jsonBody, [int]$timeoutMs) {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = 'POST'
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Accept = 'application/json'
        $req.Timeout = $timeoutMs
        $req.ReadWriteTimeout = $timeoutMs
        foreach ($hk in $headers.Keys) {
            if ($hk -eq 'User-Agent') { $req.UserAgent = [string]$headers[$hk] }
            else { $req.Headers.Add($hk, [string]$headers[$hk]) }
        }
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($jsonBody)
        $req.ContentLength = $bytes.Length
        $reqStream = $req.GetRequestStream()
        try { $reqStream.Write($bytes, 0, $bytes.Length) } finally { $reqStream.Dispose() }
        try {
            $resp = $req.GetResponse()
            try { return Read-Utf8Stream ($resp.GetResponseStream()) } finally { $resp.Dispose() }
        } catch [System.Net.WebException] {
            $code = 0
            $errText = ''
            if ($_.Exception.Response) {
                try { $code = [int]$_.Exception.Response.StatusCode } catch { }
                try { $errText = Read-Utf8Stream ($_.Exception.Response.GetResponseStream()) } catch { }
            }
            if ($code -gt 0) { throw (Friendly-HttpError $code $errText) }
            throw 'Could not reach provider (check internet connection or Ollama server).'
        }
    }

    # Newer models reject the temperature setting, so ask again without it
    function Post-ChatJson([string]$url, [hashtable]$headers, [hashtable]$payload, [int]$timeoutMs) {
        try { return Post-JsonUtf8 $url $headers ($payload | ConvertTo-Json -Depth 8 -Compress) $timeoutMs }
        catch {
            if ($_.Exception.Message -notmatch 'temperature' -or -not $payload.ContainsKey('temperature')) { throw }
            $payload.Remove('temperature')
            return Post-JsonUtf8 $url $headers ($payload | ConvertTo-Json -Depth 8 -Compress) $timeoutMs
        }
    }

    # A half-finished answer must not replace the draft
    function Stop-IfCutOff($Object, [string]$Property) {
        if ($Object.PSObject.Properties[$Property] -and [string]$Object.$Property -match '^(length|max_tokens)$') {
            throw 'The answer was cut off. Raise "Longest answer" for this model in Settings, Models, Edit.'
        }
    }

    function Clean-Output([string]$text) {
        if ([string]::IsNullOrWhiteSpace($text)) { return '' }
        $cleaned = [System.Text.RegularExpressions.Regex]::Replace($text, '(?s)<think>.*?</think>', '').Trim()
        if ($cleaned -match '(?s)^```[a-zA-Z0-9_-]*\r?\n(.*?)\r?\n```$') {
            $cleaned = $matches[1].Trim()
        }
        if ($cleaned.Length -ge 2 -and $cleaned.StartsWith('"') -and $cleaned.EndsWith('"')) {
            $inner = $cleaned.Substring(1, $cleaned.Length - 2).Trim()
            if (-not $inner.Contains('"')) { $cleaned = $inner }
        }
        return $cleaned.Trim()
    }

    $wrappedUser = "$Task`n`n<draft>`n$UserText`n</draft>"

    if ($Provider -eq 'gemini') {
        $safeModel = $Model.Trim() -replace '^models/', ''
        $url = "https://generativelanguage.googleapis.com/v1beta/models/${safeModel}:generateContent"
        $payload = @{
            systemInstruction = @{ parts = @(@{ text = $SystemPrompt }) }
            contents = @(@{ role = 'user'; parts = @(@{ text = $wrappedUser }) })
            generationConfig = @{ temperature = $Temperature; maxOutputTokens = $MaxTokens }
        } | ConvertTo-Json -Depth 10 -Compress
        $raw = Post-JsonUtf8 $url @{ 'x-goog-api-key' = $ApiKey } $payload 45000
        $obj = $raw | ConvertFrom-Json
        if (-not $obj.PSObject.Properties['candidates'] -or -not $obj.candidates -or $obj.candidates.Count -eq 0) {
            throw 'Gemini returned no response candidates.'
        }
        Stop-IfCutOff $obj.candidates[0] 'finishReason'
        $texts = @()
        foreach ($p in $obj.candidates[0].content.parts) {
            if ($p.PSObject.Properties['thought'] -and $p.thought -eq $true) { continue }
            if ($p.PSObject.Properties['text'] -and $p.text) { $texts += [string]$p.text }
        }
        $out = Clean-Output ($texts -join '')
        if (-not $out) { throw 'Gemini returned empty text.' }
        return $out
    }
    elseif ($Provider -eq 'anthropic') {
        $url = 'https://api.anthropic.com/v1/messages'
        $payload = @{
            model = $Model.Trim()
            max_tokens = $MaxTokens
            temperature = $Temperature
            system = $SystemPrompt
            messages = @(@{ role = 'user'; content = $wrappedUser })
        }
        $headers = @{
            'x-api-key' = $ApiKey
            'anthropic-version' = '2023-06-01'
            'User-Agent' = 'MasterPrompter/3.0'
        }
        $raw = Post-ChatJson $url $headers $payload 45000
        $obj = $raw | ConvertFrom-Json
        Stop-IfCutOff $obj 'stop_reason'
        $texts = @()
        foreach ($b in @($obj.content)) {
            if ($b.PSObject.Properties['type'] -and $b.type -eq 'text' -and $b.PSObject.Properties['text']) {
                $texts += [string]$b.text
            }
        }
        $out = Clean-Output ($texts -join '')
        if (-not $out) { throw 'Anthropic returned empty text.' }
        return $out
    }
    elseif ($Provider -eq 'cohere') {
        $url = 'https://api.cohere.com/v2/chat'
        $payload = @{
            model = $Model.Trim()
            temperature = $Temperature
            max_tokens = $MaxTokens
            messages = @(
                @{ role = 'system'; content = $SystemPrompt },
                @{ role = 'user'; content = $wrappedUser }
            )
        }
        $headers = @{ 'Authorization' = "Bearer $ApiKey"; 'User-Agent' = 'MasterPrompter/3.0' }
        $raw = Post-ChatJson $url $headers $payload 45000
        $obj = $raw | ConvertFrom-Json
        Stop-IfCutOff $obj 'finish_reason'
        $texts = @()
        foreach ($b in @($obj.message.content)) {
            if ($b.PSObject.Properties['text'] -and $b.text) { $texts += [string]$b.text }
        }
        $out = Clean-Output ($texts -join '')
        if (-not $out) { throw 'Cohere returned empty text.' }
        return $out
    }
    elseif ($Provider -eq 'groq' -or $Provider -eq 'openrouter' -or $Provider -eq 'openai') {
        $url = switch ($Provider) {
            'groq'       { 'https://api.groq.com/openai/v1/chat/completions' }
            'openrouter' { 'https://openrouter.ai/api/v1/chat/completions' }
            'openai'     { 'https://api.openai.com/v1/chat/completions' }
        }
        $headers = @{ 'Authorization' = "Bearer $ApiKey"; 'User-Agent' = 'MasterPrompter/3.0' }
        if ($Provider -eq 'openrouter') {
            $headers['HTTP-Referer'] = 'https://localhost'
            $headers['X-Title'] = 'Master Prompter'
        }
        $payload = @{
            model = $Model.Trim()
            messages = @(
                @{ role = 'system'; content = $SystemPrompt },
                @{ role = 'user'; content = $wrappedUser }
            )
            temperature = $Temperature
            max_tokens = $MaxTokens
        }
        # OpenAI's newer models only accept the newer name of this setting
        if ($Provider -eq 'openai') { $payload['max_completion_tokens'] = $MaxTokens; $payload.Remove('max_tokens') }
        $raw = Post-ChatJson $url $headers $payload 45000
        $obj = $raw | ConvertFrom-Json
        if (-not $obj.PSObject.Properties['choices'] -or -not $obj.choices -or $obj.choices.Count -eq 0) {
            throw 'Model returned no choices.'
        }
        Stop-IfCutOff $obj.choices[0] 'finish_reason'
        $out = Clean-Output ([string]$obj.choices[0].message.content)
        if (-not $out) { throw 'Model returned empty text.' }
        return $out
    }
    elseif ($Provider -eq 'ollama') {
        $base = if ($BaseUrl) { $BaseUrl.Trim().TrimEnd('/') } else { 'http://localhost:11434' }
        $url = "$base/api/chat"
        $payload = @{
            model = $Model.Trim()
            stream = $false
            messages = @(
                @{ role = 'system'; content = $SystemPrompt },
                @{ role = 'user'; content = $wrappedUser }
            )
            options = @{ temperature = $Temperature; num_predict = $MaxTokens }
        } | ConvertTo-Json -Depth 8 -Compress
        $raw = Post-JsonUtf8 $url @{ 'User-Agent' = 'MasterPrompter/3.0' } $payload 60000
        $obj = $raw | ConvertFrom-Json
        Stop-IfCutOff $obj 'done_reason'
        $out = Clean-Output ([string]$obj.message.content)
        if (-not $out) { throw 'Ollama returned empty text.' }
        return $out
    }
    else {
        throw "Unsupported provider: $Provider"
    }
}

# Fetch live model IDs per provider
function Fetch-ProviderModels {
    param([string]$Provider, [string]$ApiKey, [string]$BaseUrl)
    $list = New-Object System.Collections.Generic.List[string]
    function Get-JsonUtf8([string]$url, [hashtable]$headers) {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = 'GET'; $req.Timeout = 15000
        foreach ($hk in $headers.Keys) {
            if ($hk -eq 'User-Agent') { $req.UserAgent = [string]$headers[$hk] }
            else { $req.Headers.Add($hk, [string]$headers[$hk]) }
        }
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { return ($sr.ReadToEnd() | ConvertFrom-Json) } finally { $sr.Dispose(); $resp.Dispose() }
    }
    switch ($Provider) {
        'groq' {
            if (-not $ApiKey) { throw 'Enter your Groq API key first.' }
            $obj = Get-JsonUtf8 'https://api.groq.com/openai/v1/models' @{ Authorization = "Bearer $ApiKey"; 'User-Agent' = 'MasterPrompter/3.0' }
            foreach ($m in ($obj.data | Sort-Object id)) {
                $id = [string]$m.id
                if ($id -and $id -notmatch 'whisper|orpheus|guard|playai|tts|stt|embed') { $list.Add($id) }
            }
        }
        'openai' {
            if (-not $ApiKey) { throw 'Enter your OpenAI API key first.' }
            $obj = Get-JsonUtf8 'https://api.openai.com/v1/models' @{ Authorization = "Bearer $ApiKey"; 'User-Agent' = 'MasterPrompter/3.0' }
            foreach ($m in ($obj.data | Sort-Object id)) {
                $id = [string]$m.id
                if ($id -and $id -match '^(gpt|o1|o3|o4)' -and $id -notmatch 'audio|realtime|tts|whisper|embed|image') { $list.Add($id) }
            }
        }
        'anthropic' {
            if (-not $ApiKey) { throw 'Enter your Anthropic API key first.' }
            $obj = Get-JsonUtf8 'https://api.anthropic.com/v1/models' @{ 'x-api-key' = $ApiKey; 'anthropic-version' = '2023-06-01'; 'User-Agent' = 'MasterPrompter/3.0' }
            foreach ($m in ($obj.data | Sort-Object id)) { $list.Add([string]$m.id) }
        }
        'cohere' {
            if (-not $ApiKey) { throw 'Enter your Cohere API key first.' }
            $obj = Get-JsonUtf8 'https://api.cohere.com/v1/models?endpoint=chat' @{ Authorization = "Bearer $ApiKey"; 'User-Agent' = 'MasterPrompter/3.0' }
            foreach ($m in ($obj.models | Sort-Object name)) { $list.Add([string]$m.name) }
        }
        'gemini' {
            if (-not $ApiKey) { throw 'Enter your Gemini API key first.' }
            $obj = Get-JsonUtf8 'https://generativelanguage.googleapis.com/v1beta/models?pageSize=200' @{ 'x-goog-api-key' = $ApiKey }
            foreach ($m in ($obj.models | Sort-Object name)) {
                $methods = @($m.supportedGenerationMethods)
                if ($methods -contains 'generateContent') {
                    $id = ([string]$m.name) -replace '^models/', ''
                    if ($id -notmatch 'embedding|aqa|imagen|veo|tts') { $list.Add($id) }
                }
            }
        }
        'openrouter' {
            $obj = Get-JsonUtf8 'https://openrouter.ai/api/v1/models' @{ 'User-Agent' = 'MasterPrompter/3.0' }
            $list.Add('openrouter/free')
            foreach ($m in ($obj.data | Sort-Object id)) {
                $id = [string]$m.id
                if ($id -and $id.EndsWith(':free')) { $list.Add($id) }
            }
        }
        'ollama' {
            $base = if ($BaseUrl) { $BaseUrl.Trim().TrimEnd('/') } else { 'http://localhost:11434' }
            $obj = Get-JsonUtf8 "$base/api/tags" @{ 'User-Agent' = 'MasterPrompter/3.0' }
            foreach ($m in ($obj.models | Sort-Object name)) { $list.Add([string]$m.name) }
        }
    }
    return $list
}

# Instant zero-cost local intent analyzer (preserves free API quota!)
function Detect-LocalIntent {
    param([string]$DraftText, $Category)
    $t = if ($DraftText) { $DraftText.ToLowerInvariant() } else { '' }
    if ($Category -and $Category.id -ne 'auto') {
        $label = switch ($Category.id) {
            'kickstart'   { 'KICKSTART game task' }
            'tool-plugin' { 'Helper tool / plugin design' }
            'brainstorm'  { 'Brainstorming options (no building yet)' }
            'bug-report'  { 'Debugging & minimal fix' }
            'general'     { 'Clear general prompt' }
            default       { "Custom: $($Category.name)" }
        }
        if ($t -match 'fix|bug|crash|broken|error|fehler|kaputt|stürzt') { return "$label · bug focus" }
        if ($t -match 'idea|brainstorm|option|idee|überleg') { return "$label · exploring ideas" }
        if ($t -match '\bui\b|button|design|color|look|layout|farbe|knopf') { return "$label · UX / visual tweak" }
        return $label
    }
    if (-not $t.Trim()) { return 'Pick a category or start typing' }
    if ($t -match 'kickstart|surron|crv450|rookie50|wheelie|stoppie|rojo|team\.md|roblox') { return 'Detected: KICKSTART game task' }
    if ($t -match 'fix|bug|crash|broken|error|freeze|close|fehler|kaputt') { return 'Detected: Bug report / debugging' }
    if ($t -match 'button|plugin|hotkey|script|tool|extension|helper|macro') { return 'Detected: Personal tool / plugin' }
    if ($t -match 'idea|brainstorm|concept|options|compare|idee') { return 'Detected: Brainstorming ideas' }
    return 'Detected: General prompt refinement'
}

function Build-SystemPrompt {
    param($Category)
    return "$($script:CategoriesData.baseSystemPrompt)`n`nACTIVE CATEGORY ($($Category.name)):`n$($Category.instruction)"
}

function Build-RephraseSystemPrompt {
    param([string]$SourceApp = '')
    $sourceContext = if ($SourceApp) { "`n`nSOURCE APPLICATION CONTEXT: The text comes from the application '$SourceApp'. Use that only to interpret terminology; do not claim access to the application or its other contents." } else { '' }
    $base = @'
You are a careful rephrasing assistant.

Rewrite the supplied text more clearly while preserving its original meaning, language, tone, names, figures, constraints, and level of detail. Do not answer or carry out the text's request, add facts, or expand it into a different task.

If the intended meaning or a key reference is too ambiguous to rephrase confidently, do not guess. Output one short clarifying question instead. Otherwise output only the rephrased text. Never include a preamble, explanation, quotes, or code fence.
'@
    return ($base + $sourceContext)
}

# Shared dark modal XAML resource block helper
# Used by the main window and every dialog; T.Muted is the bar's color
$script:ScrollBarStyle = @'
        <Style TargetType="ScrollBar">
            <Setter Property="Width" Value="8"/>
            <Setter Property="MinWidth" Value="8"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ScrollBar">
                        <Grid Background="Transparent">
                            <Track x:Name="PART_Track" IsDirectionReversed="True">
                                <Track.DecreaseRepeatButton><RepeatButton x:Name="Back" Command="ScrollBar.PageUpCommand" Focusable="False" Opacity="0"/></Track.DecreaseRepeatButton>
                                <Track.Thumb>
                                    <Thumb>
                                        <Thumb.Template>
                                            <ControlTemplate TargetType="Thumb">
                                                <Border x:Name="Bar" Background="{DynamicResource T.Muted}" Opacity="0.5" CornerRadius="3" Margin="1"/>
                                                <ControlTemplate.Triggers>
                                                    <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bar" Property="Opacity" Value="0.9"/></Trigger>
                                                </ControlTemplate.Triggers>
                                            </ControlTemplate>
                                        </Thumb.Template>
                                    </Thumb>
                                </Track.Thumb>
                                <Track.IncreaseRepeatButton><RepeatButton x:Name="Forward" Command="ScrollBar.PageDownCommand" Focusable="False" Opacity="0"/></Track.IncreaseRepeatButton>
                            </Track>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="Orientation" Value="Horizontal">
                                <Setter TargetName="PART_Track" Property="IsDirectionReversed" Value="False"/>
                                <Setter TargetName="Back" Property="Command" Value="ScrollBar.PageLeftCommand"/>
                                <Setter TargetName="Forward" Property="Command" Value="ScrollBar.PageRightCommand"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Style.Triggers>
                <Trigger Property="Orientation" Value="Horizontal">
                    <Setter Property="Width" Value="Auto"/>
                    <Setter Property="Height" Value="8"/>
                    <Setter Property="MinHeight" Value="8"/>
                </Trigger>
            </Style.Triggers>
        </Style>
'@

$script:SharedDarkStyles = $script:ScrollBarStyle + @'
        <SolidColorBrush x:Key="T.Muted" Color="#8E939E"/>
        <!-- The corner where two scroll bars meet -->
        <SolidColorBrush x:Key="{x:Static SystemColors.ControlBrushKey}" Color="Transparent"/>
        <Style TargetType="TextBlock">
            <Setter Property="Foreground" Value="#D6D9E0"/>
            <Setter Property="FontSize" Value="12.5"/>
        </Style>
        <Style x:Key="Label" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#8E939E"/>
            <Setter Property="FontSize" Value="11"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Margin" Value="0,12,0,4"/>
        </Style>
        <Style x:Key="Input" TargetType="TextBox">
            <Setter Property="Background" Value="#202227"/>
            <Setter Property="Foreground" Value="#ECEEF2"/>
            <Setter Property="BorderBrush" Value="#32353D"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="9,6"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="CaretBrush" Value="#ECEEF2"/>
        </Style>
        <Style x:Key="PrimaryBtn" TargetType="Button">
            <Setter Property="Background" Value="#ECEEF2"/>
            <Setter Property="Foreground" Value="#141518"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="14,7"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="8" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#FFFFFF"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="Bd" Property="Background" Value="#33363E"/>
                                <Setter Property="Foreground" Value="#8E939E"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="GhostBtn" TargetType="Button">
            <Setter Property="Background" Value="#24262C"/>
            <Setter Property="Foreground" Value="#D6D9E0"/>
            <Setter Property="BorderBrush" Value="#33363E"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="11,6"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8" Padding="{TemplateBinding Padding}"
                                RenderTransformOrigin="0.5,0.5">
                            <Border.RenderTransform><ScaleTransform ScaleX="1" ScaleY="1"/></Border.RenderTransform>
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#2E3138"/>
                                <Setter Property="Foreground" Value="#FFFFFF"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="DangerBtn" TargetType="Button">
            <Setter Property="Background" Value="#352024"/>
            <Setter Property="Foreground" Value="#F87171"/>
            <Setter Property="BorderBrush" Value="#5C2E35"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="10,5"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="7" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#48272D"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="DarkCombo" TargetType="ComboBox">
            <Setter Property="Foreground" Value="#ECEEF2"/>
            <Setter Property="Background" Value="#202227"/>
            <Setter Property="BorderBrush" Value="#32353D"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Height" Value="32"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <ToggleButton Focusable="False"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"
                                          ClickMode="Press">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border x:Name="Bd" Background="#202227" BorderBrush="#32353D" BorderThickness="1" CornerRadius="6" Padding="10,0,26,0">
                                            <TextBlock Text="▾" Foreground="#8E939E" FontSize="11" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,-16,0"/>
                                        </Border>
                                        <ControlTemplate.Triggers>
                                            <Trigger Property="IsMouseOver" Value="True">
                                                <Setter TargetName="Bd" Property="Background" Value="#282B31"/>
                                                <Setter TargetName="Bd" Property="BorderBrush" Value="#434752"/>
                                            </Trigger>
                                        </ControlTemplate.Triggers>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}"
                                              Margin="10,0,26,0" VerticalAlignment="Center" HorizontalAlignment="Left"/>
                            <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                                <Border Background="#1B1C20" BorderBrush="#343740" BorderThickness="1" CornerRadius="8" Margin="0,4,0,0" Padding="4" MinWidth="{TemplateBinding ActualWidth}">
                                    <ScrollViewer MaxHeight="240" VerticalScrollBarVisibility="Auto">
                                        <StackPanel IsItemsHost="True"/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Setter Property="ItemContainerStyle">
                <Setter.Value>
                    <Style TargetType="ComboBoxItem">
                        <Setter Property="Foreground" Value="#DFE2E8"/>
                        <Setter Property="Background" Value="Transparent"/>
                        <Setter Property="Padding" Value="9,6"/>
                        <Setter Property="FontSize" Value="12.5"/>
                        <Setter Property="Cursor" Value="Hand"/>
                        <Setter Property="Template">
                            <Setter.Value>
                                <ControlTemplate TargetType="ComboBoxItem">
                                    <Border x:Name="ItemBd" Background="{TemplateBinding Background}" CornerRadius="5" Padding="{TemplateBinding Padding}">
                                        <ContentPresenter/>
                                    </Border>
                                    <ControlTemplate.Triggers>
                                        <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="ItemBd" Property="Background" Value="#2C2F36"/></Trigger>
                                        <Trigger Property="IsSelected" Value="True"><Setter TargetName="ItemBd" Property="Background" Value="#363A43"/><Setter Property="Foreground" Value="#FFFFFF"/></Trigger>
                                    </ControlTemplate.Triggers>
                                </ControlTemplate>
                            </Setter.Value>
                        </Setter>
                    </Style>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="DarkEditableCombo" TargetType="ComboBox">
            <Setter Property="Foreground" Value="#ECEEF2"/>
            <Setter Property="Background" Value="#202227"/>
            <Setter Property="BorderBrush" Value="#32353D"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Height" Value="32"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <Border Background="#202227" BorderBrush="#32353D" BorderThickness="1" CornerRadius="6"/>
                            <TextBox x:Name="PART_EditableTextBox" Background="Transparent" Foreground="#ECEEF2" CaretBrush="#ECEEF2"
                                     BorderThickness="0" Margin="8,0,28,0" VerticalAlignment="Center" FontSize="12.5"/>
                            <ToggleButton Focusable="False" HorizontalAlignment="Right" Width="26"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}" ClickMode="Press">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border Background="Transparent" Cursor="Hand">
                                            <TextBlock Text="▾" Foreground="#8E939E" FontSize="11" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                        </Border>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                                <Border Background="#1B1C20" BorderBrush="#343740" BorderThickness="1" CornerRadius="8" Margin="0,4,0,0" Padding="4" MinWidth="{TemplateBinding ActualWidth}">
                                    <ScrollViewer MaxHeight="240" VerticalScrollBarVisibility="Auto">
                                        <StackPanel IsItemsHost="True"/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Setter Property="ItemContainerStyle">
                <Setter.Value>
                    <Style TargetType="ComboBoxItem">
                        <Setter Property="Foreground" Value="#DFE2E8"/>
                        <Setter Property="Background" Value="Transparent"/>
                        <Setter Property="Padding" Value="9,6"/>
                        <Setter Property="FontSize" Value="12.5"/>
                        <Setter Property="Cursor" Value="Hand"/>
                        <Setter Property="Template">
                            <Setter.Value>
                                <ControlTemplate TargetType="ComboBoxItem">
                                    <Border x:Name="ItemBd" Background="{TemplateBinding Background}" CornerRadius="5" Padding="{TemplateBinding Padding}">
                                        <ContentPresenter/>
                                    </Border>
                                    <ControlTemplate.Triggers>
                                        <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="ItemBd" Property="Background" Value="#2C2F36"/></Trigger>
                                        <Trigger Property="IsSelected" Value="True"><Setter TargetName="ItemBd" Property="Background" Value="#363A43"/><Setter Property="Foreground" Value="#FFFFFF"/></Trigger>
                                    </ControlTemplate.Triggers>
                                </ControlTemplate>
                            </Setter.Value>
                        </Setter>
                    </Style>
                </Setter.Value>
            </Setter>
        </Style>
'@

# Load initial data
$script:CategoriesData = Load-Categories
$script:Config = Load-Config
$script:AssistVisible = [bool]$script:Config.assistVisible
$script:SnowEnabled = [bool]$script:Config.snowEnabled

# Ensure activeCategoryId exists
if (-not (Get-CategoryById $script:Config.activeCategoryId)) {
    $script:Config.activeCategoryId = $script:CategoriesData.categories[0].id
}

# Main Composer XAML
[xml]$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Master Prompter"
        Width="460"
        Height="380"
        MinWidth="440"
        MinHeight="330"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="True"
        ResizeMode="NoResize"
        FontFamily="Segoe UI">
    <Window.Resources>
        <!--ScrollBarStyle-->

        <!-- The Master Prompter logo, same drawing as MasterPrompter.ico -->
        <DrawingImage x:Key="Logo">
            <DrawingImage.Drawing>
                <DrawingGroup>
                    <GeometryDrawing Brush="#17181C">
                        <GeometryDrawing.Pen><Pen Brush="#4B5163" Thickness="11"/></GeometryDrawing.Pen>
                        <GeometryDrawing.Geometry><RectangleGeometry Rect="16,16,225,225" RadiusX="58" RadiusY="58"/></GeometryDrawing.Geometry>
                    </GeometryDrawing>
                    <GeometryDrawing Brush="#ECEEF2" Geometry="M128,52 L148,107 L206,128 L148,150 L128,206 L107,150 L52,128 L107,107 Z"/>
                </DrawingGroup>
            </DrawingImage.Drawing>
        </DrawingImage>

        <!-- One look for every button. Colours come from the theme (T.*) or from the button itself. -->
        <ControlTemplate x:Key="ThemeButton" TargetType="Button">
            <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8" RenderTransformOrigin="0.5,0.5">
                <Border.RenderTransform><ScaleTransform ScaleX="1" ScaleY="1"/></Border.RenderTransform>
                <Grid>
                    <Border x:Name="Hover" Background="{DynamicResource T.Text}" CornerRadius="7" Opacity="0"/>
                    <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Grid>
            </Border>
            <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="Hover" Storyboard.TargetProperty="Opacity" To="0.12" Duration="0:0:0.15"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="Hover" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.15"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
                </Trigger>
                <Trigger Property="IsPressed" Value="True">
                <Trigger.EnterActions><BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="Bd" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleX)" To="0.965" Duration="0:0:0.07"/>
                    <DoubleAnimation Storyboard.TargetName="Bd" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleY)" To="0.965" Duration="0:0:0.07"/>
                </Storyboard></BeginStoryboard></Trigger.EnterActions>
                <Trigger.ExitActions><BeginStoryboard><Storyboard>
                    <DoubleAnimation Storyboard.TargetName="Bd" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleX)" To="1" Duration="0:0:0.12"/>
                    <DoubleAnimation Storyboard.TargetName="Bd" Storyboard.TargetProperty="(UIElement.RenderTransform).(ScaleTransform.ScaleY)" To="1" Duration="0:0:0.12"/>
                </Storyboard></BeginStoryboard></Trigger.ExitActions>
                </Trigger>
                <Trigger Property="IsKeyboardFocused" Value="True">
                    <Setter TargetName="Bd" Property="BorderBrush" Value="{DynamicResource T.Accent}"/>
                    <Setter TargetName="Bd" Property="BorderThickness" Value="1.5"/>
                </Trigger>
                <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
        </ControlTemplate>

        <Style x:Key="GhostIconBtn" TargetType="Button">
            <Setter Property="Template" Value="{StaticResource ThemeButton}"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="{DynamicResource T.Muted}"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Height" Value="25"/>
            <Setter Property="MinWidth" Value="25"/>
            <Setter Property="Padding" Value="5,0"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>

        <Style x:Key="PillBtn" TargetType="Button">
            <Setter Property="Template" Value="{StaticResource ThemeButton}"/>
            <Setter Property="Background" Value="{DynamicResource T.Button}"/>
            <Setter Property="Foreground" Value="{DynamicResource T.Text}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource T.Border}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Height" Value="30"/>
            <Setter Property="Padding" Value="9,0"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>

        <Style x:Key="EdgeTabStyle" TargetType="Button">
            <Setter Property="Template" Value="{StaticResource ThemeButton}"/>
            <Setter Property="Background" Value="{DynamicResource T.Main}"/>
            <Setter Property="Foreground" Value="{DynamicResource T.MainText}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource T.Accent}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>

        <Style x:Key="CopyBtnStyle" TargetType="Button">
            <Setter Property="Template" Value="{StaticResource ThemeButton}"/>
            <Setter Property="Background" Value="{DynamicResource T.Copy}"/>
            <Setter Property="Foreground" Value="{DynamicResource T.CopyText}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource T.Main}"/>
            <Setter Property="BorderThickness" Value="1.5"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>

        <Style x:Key="SendBtn" TargetType="Button">
            <Setter Property="Template" Value="{StaticResource ThemeButton}"/>
            <Setter Property="Background" Value="{DynamicResource T.Main}"/>
            <Setter Property="Foreground" Value="{DynamicResource T.MainText}"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Height" Value="38"/>
            <Setter Property="MinWidth" Value="154"/>
            <Setter Property="Padding" Value="16,0"/>
            <Setter Property="FontSize" Value="13"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>

        <Style x:Key="PickerCombo" TargetType="ComboBox">
            <Setter Property="Foreground" Value="{DynamicResource T.Text}"/>
            <Setter Property="Background" Value="{DynamicResource T.Button}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource T.Border}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Height" Value="36"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <ToggleButton Focusable="False" IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}" ClickMode="Press">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border Background="{Binding Background, RelativeSource={RelativeSource AncestorType=ComboBox}}" BorderBrush="{Binding BorderBrush, RelativeSource={RelativeSource AncestorType=ComboBox}}" BorderThickness="1" CornerRadius="10">
                                            <Grid>
                                                <Border x:Name="Hover" Background="{DynamicResource T.Text}" CornerRadius="9" Opacity="0"/>
                                                <TextBlock Text="▾" Foreground="{DynamicResource T.Muted}" FontSize="10" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,10,0"/>
                                            </Grid>
                                        </Border>
                                        <ControlTemplate.Triggers>
                                            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Hover" Property="Opacity" Value="0.1"/></Trigger>
                                        </ControlTemplate.Triggers>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}"
                                              Margin="11,0,24,0" VerticalAlignment="Center" HorizontalAlignment="Left"/>
                            <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Top" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                                <Border Background="{DynamicResource T.Panel}" BorderBrush="{DynamicResource T.Border}" BorderThickness="1" CornerRadius="12" Margin="0,0,0,6" Padding="5" MinWidth="185">
                                    <Border.Effect>
                                        <DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.5" Color="#000000"/>
                                    </Border.Effect>
                                    <ScrollViewer MaxHeight="260" VerticalScrollBarVisibility="Auto">
                                        <StackPanel IsItemsHost="True"/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Setter Property="ItemContainerStyle">
                <Setter.Value>
                    <Style TargetType="ComboBoxItem">
                        <Setter Property="Foreground" Value="{DynamicResource T.Text}"/>
                        <Setter Property="Background" Value="Transparent"/>
                        <Setter Property="Padding" Value="9,6"/>
                        <Setter Property="FontSize" Value="12"/>
                        <Setter Property="Cursor" Value="Hand"/>
                        <Setter Property="Template">
                            <Setter.Value>
                                <ControlTemplate TargetType="ComboBoxItem">
                                    <Border x:Name="ItemBd" Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                                        <ContentPresenter/>
                                    </Border>
                                    <ControlTemplate.Triggers>
                                        <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="ItemBd" Property="Background" Value="{DynamicResource T.Border}"/></Trigger>
                                        <Trigger Property="IsSelected" Value="True"><Setter TargetName="ItemBd" Property="Background" Value="{DynamicResource T.Main}"/><Setter Property="Foreground" Value="{DynamicResource T.MainText}"/></Trigger>
                                    </ControlTemplate.Triggers>
                                </ControlTemplate>
                            </Setter.Value>
                        </Setter>
                    </Style>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Menus, styled like the drop-down lists -->
        <Style TargetType="ContextMenu">
            <Setter Property="Foreground" Value="{DynamicResource T.Text}"/>
            <Setter Property="FontFamily" Value="Segoe UI"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ContextMenu">
                        <Border Background="{DynamicResource T.Panel}" BorderBrush="{DynamicResource T.Border}" BorderThickness="1" CornerRadius="12" Padding="5">
                            <ScrollViewer VerticalScrollBarVisibility="Auto">
                                <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle"/>
                            </ScrollViewer>
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="MenuItem">
            <Setter Property="Foreground" Value="{DynamicResource T.Text}"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="MenuItem">
                        <Border x:Name="ItemBd" Background="Transparent" CornerRadius="6" Padding="6,6,9,6">
                            <Grid>
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="20"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <TextBlock x:Name="Check" Text="✓" Foreground="{DynamicResource T.Accent}" FontWeight="Bold" VerticalAlignment="Center" Visibility="Hidden"/>
                                <ContentPresenter Grid.Column="1" ContentSource="Header" VerticalAlignment="Center"/>
                                <TextBlock x:Name="Arrow" Grid.Column="2" Text="›" Foreground="{DynamicResource T.Muted}" Margin="16,0,0,0" VerticalAlignment="Center" Visibility="Collapsed"/>
                                <Popup x:Name="PART_Popup" Placement="Right" HorizontalOffset="10" VerticalOffset="-12" AllowsTransparency="True" Focusable="False"
                                       IsOpen="{Binding IsSubmenuOpen, RelativeSource={RelativeSource TemplatedParent}}">
                                    <Border Background="{DynamicResource T.Panel}" BorderBrush="{DynamicResource T.Border}" BorderThickness="1" CornerRadius="12" Padding="5">
                                        <ScrollViewer VerticalScrollBarVisibility="Auto">
                                            <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle"/>
                                        </ScrollViewer>
                                    </Border>
                                </Popup>
                            </Grid>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="ItemBd" Property="Background" Value="{DynamicResource T.Border}"/></Trigger>
                            <Trigger Property="IsChecked" Value="True"><Setter TargetName="Check" Property="Visibility" Value="Visible"/></Trigger>
                            <Trigger Property="HasItems" Value="True"><Setter TargetName="Arrow" Property="Visibility" Value="Visible"/></Trigger>
                            <Trigger Property="IsEnabled" Value="False"><Setter Property="Foreground" Value="{DynamicResource T.Muted}"/></Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="{x:Static MenuItem.SeparatorStyleKey}" TargetType="Separator">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Separator"><Border Height="1" Margin="8,5" Background="{DynamicResource T.Border}"/></ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="ChipBtn" TargetType="Button">
            <Setter Property="Template" Value="{StaticResource ThemeButton}"/>
            <Setter Property="Background" Value="{DynamicResource T.Button}"/>
            <Setter Property="Foreground" Value="{DynamicResource T.Text}"/>
            <Setter Property="BorderBrush" Value="{DynamicResource T.Border}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="8,3"/>
            <Setter Property="Margin" Value="0,3,5,0"/>
            <Setter Property="FontSize" Value="11"/>
            <Setter Property="Cursor" Value="Hand"/>
        </Style>
    </Window.Resources>

    <Grid ClipToBounds="True">
    <DockPanel x:Name="EdgePanel" Visibility="Collapsed">
        <Button x:Name="TabPinBtn" DockPanel.Dock="Bottom" Style="{StaticResource GhostIconBtn}" Background="{DynamicResource T.Window}" Height="24" Margin="0,2,0,0" Padding="0">
            <TextBlock Text="Pin" FontSize="11" FontWeight="SemiBold"/>
        </Button>
        <Button x:Name="EdgeTab" Style="{StaticResource EdgeTabStyle}" AutomationProperties.Name="Show Master Prompter">
            <StackPanel>
                <TextBlock x:Name="EdgeTabArrow" Text="‹" FontSize="22" FontWeight="Bold" HorizontalAlignment="Center" Margin="0,-6,0,4"/>
                <Image Source="{StaticResource Logo}" Width="22" Height="22"/>
            </StackPanel>
        </Button>
    </DockPanel>
    <Grid x:Name="MainPanel" Margin="12">
        <Grid.RenderTransform><TranslateTransform x:Name="MainPanelSlide"/></Grid.RenderTransform>
        <Border x:Name="CardBorder" Background="{DynamicResource T.Window}" BorderBrush="{DynamicResource T.Border}" BorderThickness="1" CornerRadius="14">
            <Border.Effect>
                <DropShadowEffect BlurRadius="30" ShadowDepth="6" Opacity="0.58" Color="#000000"/>
            </Border.Effect>

            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="40"/>
                    <RowDefinition Height="*"/>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>

                <!-- Header / Drag Strip -->
                <Grid x:Name="HeaderBar" Grid.Row="0" Background="Transparent" Cursor="SizeAll" Margin="4,2,4,0">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>

                    <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center" Margin="8,0,0,0">
                        <Image Source="{StaticResource Logo}" Width="24" Height="24" VerticalAlignment="Center"/>
                        <TextBlock x:Name="TitleText" Text="Master Prompter" Foreground="{DynamicResource T.Text}" FontSize="12.5" FontWeight="SemiBold" VerticalAlignment="Center" Margin="8,0,0,0"/>
                    </StackPanel>

                    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,4,0">
                        <Button x:Name="AssistToggleBtn" Style="{StaticResource GhostIconBtn}" Height="26" ToolTip="Show or hide suggestions for your prompt">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="✦" Foreground="{DynamicResource T.Accent}" FontSize="11" Margin="0,0,5,0"/>
                                <TextBlock x:Name="AssistToggleLabel" Text="Assist" FontSize="11"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="SnowToggleBtn" Style="{StaticResource GhostIconBtn}" Height="26"
                                Focusable="True"
                                AutomationProperties.Name="Toggle Snow"
                                AutomationProperties.HelpText="Toggle falling snow overlay on the Master Prompter window"
                                ToolTip="Snow effect on or off">
                            <TextBlock x:Name="SnowToggleLabel" Text="❄" FontSize="12"/>
                        </Button>
                        <Button x:Name="PinBtn" Style="{StaticResource GhostIconBtn}" Height="26">
                            <TextBlock Text="Pin" FontSize="11" FontWeight="SemiBold"/>
                        </Button>
                        <Button x:Name="ManageModelsBtn" Style="{StaticResource GhostIconBtn}" Height="26" AutomationProperties.Name="Settings" ToolTip="Settings">
                            <TextBlock Text="⚙" FontSize="12.5"/>
                        </Button>
                        <Button x:Name="SideHideBtn" Style="{StaticResource GhostIconBtn}" Height="26" Background="{DynamicResource T.Copy}" Foreground="{DynamicResource T.CopyText}" Margin="3,0"
                                AutomationProperties.Name="Hide to the side of the screen" ToolTip="Slide to the side of the screen">
                            <TextBlock x:Name="SideHideLabel" Text="Hide ›" FontSize="11" FontWeight="SemiBold"/>
                        </Button>
                        <Button x:Name="HideBtn" Style="{StaticResource GhostIconBtn}" Height="26" ToolTip="Minimize to taskbar">
                            <TextBlock Text="–" FontSize="14" Margin="0,-2,0,0"/>
                        </Button>
                        <Button x:Name="CloseBtn" Style="{StaticResource GhostIconBtn}" Height="26" ToolTip="Exit Master Prompter">
                            <TextBlock Text="×" FontSize="15" Margin="0,-1,0,0"/>
                        </Button>
                    </StackPanel>
                </Grid>

                <!-- Prompt Composer Box -->
                <Border x:Name="PromptFrame" Grid.Row="1" Margin="10,0,10,8" Background="{DynamicResource T.Panel}" BorderBrush="{DynamicResource T.Border}" BorderThickness="1" CornerRadius="10" Padding="10,6,6,6">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="24"/>
                            <RowDefinition Height="*"/>
                        </Grid.RowDefinitions>
                        <Grid Grid.Row="0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <DockPanel VerticalAlignment="Center">
                                <Border x:Name="StatusDot" Width="7" Height="7" CornerRadius="4" Background="{DynamicResource T.Good}" Margin="0,0,7,0" VerticalAlignment="Center"/>
                                <TextBlock x:Name="StatusHint" Text="" Foreground="{DynamicResource T.Muted}" FontSize="11" VerticalAlignment="Center"
                                           Margin="0,0,8,0" TextTrimming="CharacterEllipsis"/>
                            </DockPanel>
                            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                                <Button x:Name="UndoBtn" Style="{StaticResource PillBtn}" Width="26" Height="22" IsEnabled="False" Margin="0,0,4,0" Padding="0" ToolTip="Undo">
                                <TextBlock Text="↩" FontSize="11"/>
                            </Button>
                                <Button x:Name="RedoBtn" Style="{StaticResource PillBtn}" Width="26" Height="22" IsEnabled="False" Margin="0,0,4,0" Padding="0" ToolTip="Redo">
                                <TextBlock Text="↪" FontSize="11"/>
                            </Button>
                                <Button x:Name="ClearBtn" Style="{StaticResource PillBtn}" Height="22" Padding="8,0"
                                        Foreground="{DynamicResource T.Bad}" AutomationProperties.Name="Clear this draft text"
                                        ToolTip="Clear the text. Undo brings it back.">
                                    <StackPanel Orientation="Horizontal">
                                        <TextBlock Text="⌫" FontSize="11" Margin="0,0,4,0"/>
                                        <TextBlock Text="Clear" FontSize="10"/>
                                    </StackPanel>
                                </Button>
                            </StackPanel>
                        </Grid>
                        <Grid Grid.Row="1" Margin="0,4,0,0">
                            <TextBlock x:Name="PlaceholderText"
                                       Text="Write a rough prompt. Add details, constraints, or the outcome you want."
                                       Foreground="{DynamicResource T.Muted}" FontSize="13" TextWrapping="Wrap" IsHitTestVisible="False" Margin="2,2,10,0"/>
                            <TextBox x:Name="PromptBox" Background="Transparent" Foreground="{DynamicResource T.Text}" CaretBrush="{DynamicResource T.Accent}"
                                     SelectionBrush="{DynamicResource T.Main}" BorderThickness="0" FontSize="13" AcceptsReturn="True"
                                     TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" Padding="1,2,4,2"/>
                        </Grid>
                    </Grid>
                </Border>

                <!-- Green pulse when a result is ready; an overlay, so nothing moves -->
                <Border x:Name="DoneGlow" Grid.Row="1" Margin="10,0,10,8" BorderBrush="{DynamicResource T.Good}" BorderThickness="2" CornerRadius="10"
                        Opacity="0" IsHitTestVisible="False"/>

                <!-- Intent & Suggestion Panel -->
                <Border x:Name="AssistPanel" Grid.Row="2" Margin="10,0,10,8" Background="{DynamicResource T.Panel}" BorderBrush="{DynamicResource T.Border}" BorderThickness="1" CornerRadius="10" Padding="8,4,4,4">
                    <Grid>
                        <Grid.RowDefinitions>
                            <RowDefinition Height="Auto"/>
                            <RowDefinition Height="Auto"/>
                        </Grid.RowDefinitions>
                        <Grid Grid.Row="0">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <StackPanel Grid.Column="0" Orientation="Horizontal" VerticalAlignment="Center">
                                <TextBlock Text="✦  ASSIST" Foreground="{DynamicResource T.Accent}" FontSize="9.5" FontWeight="Bold" VerticalAlignment="Center" Margin="0,0,9,0"/>
                                <TextBlock x:Name="IntentLabel" Text="Ready when you are" Foreground="{DynamicResource T.Text}" FontSize="11" FontWeight="SemiBold" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
                            </StackPanel>
                            <StackPanel Grid.Column="1" Orientation="Horizontal">
                                <Button x:Name="ReanalyzeBtn" Style="{StaticResource GhostIconBtn}" Height="24" MinWidth="24" Padding="4,0" ToolTip="Re-analyze intent from draft">
                                    <TextBlock Text="↻" FontSize="11.5"/>
                                </Button>
                                <Button x:Name="DismissAssistBtn" Style="{StaticResource GhostIconBtn}" Height="24" MinWidth="24" Padding="4,0" ToolTip="Hide suggestion panel">
                                    <TextBlock Text="×" FontSize="12"/>
                                </Button>
                            </StackPanel>
                        </Grid>
                        <ScrollViewer Grid.Row="1" MaxHeight="54" Margin="0,3,0,0" VerticalScrollBarVisibility="Auto">
                            <WrapPanel x:Name="SuggestionChips"/>
                        </ScrollViewer>
                    </Grid>
                </Border>

                <!-- Bottom controls -->
                <StackPanel Grid.Row="3" Margin="10,0,10,10">
                    <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="2*"/>
                            <ColumnDefinition Width="3*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <ComboBox x:Name="CategoryCombo" Style="{StaticResource PickerCombo}" Height="28" Margin="0,0,6,0"
                                  ToolTip="What kind of prompt you are writing"/>
                        <ComboBox x:Name="ModelCombo" Grid.Column="1" Style="{StaticResource PickerCombo}" Height="28" Margin="0,0,6,0"
                                  ToolTip="The AI model that rewrites your text"/>
                        <Button x:Name="NewModelBtn" Grid.Column="2" Style="{StaticResource PillBtn}" Height="28" ToolTip="Add another AI model">
                            <TextBlock x:Name="NewModelLabel" Text="+ Model"/>
                        </Button>
                    </Grid>

                    <!-- Rewrite the draft above -->
                    <Grid Margin="0,0,0,6">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="2*"/>
                            <ColumnDefinition Width="3*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Button x:Name="RephraseBtn" Style="{StaticResource PillBtn}" Grid.Column="0" Height="32" Margin="0,0,6,0" Padding="6,0"
                                AutomationProperties.Name="Rephrase current prompt" ToolTip="Says the same thing more clearly">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="↻" Foreground="{DynamicResource T.Accent}" FontSize="13" Margin="0,0,5,0"/>
                                <TextBlock Text="Rephrase"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="EnhanceBtn" Grid.Column="1" Style="{StaticResource SendBtn}" Height="32" MinWidth="0" Margin="0,0,6,0" Padding="6,0" ToolTip="Turns your draft into a detailed prompt (Ctrl+Enter)">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock x:Name="EnhanceLabel" Text="Master Prompter"/>
                                <TextBlock x:Name="EnhanceArrow" Text=" ↵" Opacity="0.65" FontWeight="Normal"/>
                                <ProgressBar x:Name="ProcessingProgress" Width="28" Height="4" Margin="8,0,0,0" IsIndeterminate="True"
                                             Visibility="Collapsed" Foreground="{DynamicResource T.MainText}" Background="#4C5B9B"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="CopyBtn" Style="{StaticResource CopyBtnStyle}" Grid.Column="2" Height="32" MinWidth="76" Padding="8,0" ToolTip="Copy the text above">
                            <TextBlock x:Name="CopyLabel" Text="Copy"/>
                        </Button>
                    </Grid>

                    <!-- Rewrite text from the app used last -->
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="3*"/>
                            <ColumnDefinition Width="4*"/>
                            <ColumnDefinition Width="5*"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock x:Name="OtherAppLabel" Foreground="{DynamicResource T.Good}" FontSize="9.5" FontWeight="SemiBold" VerticalAlignment="Center" Margin="2,0,8,0">FROM<LineBreak/>OTHER APP</TextBlock>
                        <Button x:Name="ExternalRephraseBtn" Style="{StaticResource PillBtn}" Grid.Column="1" Height="28" Margin="0,0,6,0"
                                AutomationProperties.Name="Rephrase text from other app" ToolTip="Rephrases the text in the app you used last. No copying needed.">
                            <TextBlock Text="Rephrase"/>
                        </Button>
                        <Button x:Name="ExternalEnhanceBtn" Style="{StaticResource PillBtn}" Grid.Column="2" Height="28" Margin="0,0,6,0"
                                AutomationProperties.Name="Master Prompt text from other app" ToolTip="Runs Master Prompter on the text in the app you used last. No copying needed.">
                            <TextBlock Text="Master Prompt"/>
                        </Button>
                        <Button x:Name="PutBackBtn" Style="{StaticResource PillBtn}" Grid.Column="3" Height="28" IsEnabled="False"
                                ToolTipService.ShowOnDisabled="True" ToolTip="First use Rephrase or Master Prompt on text from another app.">
                            <TextBlock Text="Copy Back to App"/>
                        </Button>
                    </Grid>
                </StackPanel>

                <!-- Corner Resize Thumb -->
                <Thumb x:Name="ResizeThumb" Grid.Row="3" Width="14" Height="14" HorizontalAlignment="Right" VerticalAlignment="Bottom" Cursor="SizeNWSE" Margin="0,0,3,3">
                    <Thumb.Template>
                        <ControlTemplate TargetType="Thumb">
                            <Border Background="Transparent">
                                <TextBlock Text="◢" FontSize="9" Foreground="{DynamicResource T.Muted}" HorizontalAlignment="Right" VerticalAlignment="Bottom"/>
                            </Border>
                        </ControlTemplate>
                    </Thumb.Template>
                </Thumb>
                <!-- Click-through Snow Overlay Canvas (clipped to CardBorder rounded corners) -->
                <Canvas x:Name="SnowCanvas" Grid.Row="0" Grid.RowSpan="4"
                        IsHitTestVisible="False" ClipToBounds="True"
                        Visibility="Collapsed" Panel.ZIndex="10"/>
            </Grid>
        </Border>
    </Grid>
    <!-- Shows which part a click would choose while picking a colour -->
    <Border x:Name="PickOutline" BorderBrush="#FFD54A" BorderThickness="2" CornerRadius="6" Visibility="Collapsed"
            HorizontalAlignment="Left" VerticalAlignment="Top" IsHitTestVisible="False" Panel.ZIndex="20"/>
    </Grid>
</Window>
'@.Replace('<!--ScrollBarStyle-->', $script:ScrollBarStyle)

$reader = New-Object System.Xml.XmlNodeReader($mainXaml)
$script:Window = [Windows.Markup.XamlReader]::Load($reader)

# Apply custom .ico to taskbar & window icon (replaces default PowerShell icon)
$script:WpfAppIcon = $null
if (Test-Path $script:IconPath) {
    try {
        $uri = New-Object System.Uri($script:IconPath, [System.UriKind]::Absolute)
        $script:WpfAppIcon = [System.Windows.Media.Imaging.BitmapFrame]::Create($uri)
        $script:Window.Icon = $script:WpfAppIcon
    } catch { }
}

$script:CardBorder = $script:Window.FindName('CardBorder')
$script:HeaderBar = $script:Window.FindName('HeaderBar')
$script:StatusDot = $script:Window.FindName('StatusDot')
$script:StatusHint = $script:Window.FindName('StatusHint')
$script:AssistToggleBtn = $script:Window.FindName('AssistToggleBtn')
$script:AssistToggleLabel = $script:Window.FindName('AssistToggleLabel')
$script:SnowToggleBtn = $script:Window.FindName('SnowToggleBtn')
$script:SnowCanvas = $script:Window.FindName('SnowCanvas')
$script:PinBtn = $script:Window.FindName('PinBtn')
$script:ManageModelsBtn = $script:Window.FindName('ManageModelsBtn')
$script:HideBtn = $script:Window.FindName('HideBtn')
$script:CloseBtn = $script:Window.FindName('CloseBtn')
$script:PlaceholderText = $script:Window.FindName('PlaceholderText')
$script:PromptBox = $script:Window.FindName('PromptBox')
$script:AssistPanel = $script:Window.FindName('AssistPanel')
$script:IntentLabel = $script:Window.FindName('IntentLabel')
$script:ReanalyzeBtn = $script:Window.FindName('ReanalyzeBtn')
$script:DismissAssistBtn = $script:Window.FindName('DismissAssistBtn')
$script:SuggestionChips = $script:Window.FindName('SuggestionChips')
$script:CategoryCombo = $script:Window.FindName('CategoryCombo')
$script:ModelCombo = $script:Window.FindName('ModelCombo')
$script:NewModelBtn = $script:Window.FindName('NewModelBtn')
$script:UndoBtn = $script:Window.FindName('UndoBtn')
$script:RedoBtn = $script:Window.FindName('RedoBtn')
$script:CopyBtn = $script:Window.FindName('CopyBtn')
$script:MainPanel = $script:Window.FindName('MainPanel')
$script:MainPanelSlide = $script:Window.FindName('MainPanelSlide')
$script:EdgePanel = $script:Window.FindName('EdgePanel')
$script:PickOutline = $script:Window.FindName('PickOutline')
$script:EdgeTab = $script:Window.FindName('EdgeTab')
$script:TabPinBtn = $script:Window.FindName('TabPinBtn')
$script:EdgeTabArrow = $script:Window.FindName('EdgeTabArrow')
$script:SideHideBtn = $script:Window.FindName('SideHideBtn')
$script:SideHideLabel = $script:Window.FindName('SideHideLabel')
$script:ClearBtn = $script:Window.FindName('ClearBtn')
$script:RephraseBtn = $script:Window.FindName('RephraseBtn')
$script:ExternalRephraseBtn = $script:Window.FindName('ExternalRephraseBtn')
$script:ExternalEnhanceBtn = $script:Window.FindName('ExternalEnhanceBtn')
$script:PutBackBtn = $script:Window.FindName('PutBackBtn')
$script:DoneGlow = $script:Window.FindName('DoneGlow')
$script:CopyLabel = $script:Window.FindName('CopyLabel')
$script:EnhanceBtn = $script:Window.FindName('EnhanceBtn')
$script:EnhanceLabel = $script:Window.FindName('EnhanceLabel')
$script:EnhanceArrow = $script:Window.FindName('EnhanceArrow')
$script:ProcessingProgress = $script:Window.FindName('ProcessingProgress')
$script:ResizeThumb = $script:Window.FindName('ResizeThumb')

# Every part of the window that can be coloured. The values are its normal theme colours; '' keeps the look of its button style.
$button = { @{ Background = ''; Text = ''; Border = '' } }
$script:Parts = [ordered]@{
    CardBorder          = @{ Label = 'Window'; Colors = @{ Background = 'Window'; Border = 'Border' } }
    TitleText           = @{ Label = 'Title'; Colors = @{ Text = 'Text' } }
    PromptFrame         = @{ Label = 'Text area'; Colors = @{ Background = 'Panel'; Border = 'Border' } }
    PromptBox           = @{ Label = 'Your text'; Colors = @{ Text = 'Text' } }
    AssistPanel         = @{ Label = 'Assist panel'; Colors = @{ Background = 'Panel'; Border = 'Border' } }
    AssistToggleBtn     = @{ Label = 'Assist button'; Colors = @{ Background = ''; Text = 'Muted' } }
    SnowToggleBtn       = @{ Label = 'Snow button'; Colors = @{ Background = ''; Text = 'Muted' } }
    PinBtn              = @{ Label = 'Pin button'; Colors = @{ Background = ''; Text = 'Good' } }
    ManageModelsBtn     = @{ Label = 'Settings button'; Colors = @{ Background = ''; Text = '' } }
    SideHideBtn         = @{ Label = 'Hide button'; Colors = @{ Background = 'Copy'; Text = 'CopyText' } }
    HideBtn             = @{ Label = 'Minimize button'; Colors = @{ Background = ''; Text = '' } }
    CloseBtn            = @{ Label = 'Close button'; Colors = @{ Background = ''; Text = '' } }
    UndoBtn             = @{ Label = 'Undo button'; Colors = & $button }
    RedoBtn             = @{ Label = 'Redo button'; Colors = & $button }
    ClearBtn            = @{ Label = 'Clear button'; Colors = @{ Background = ''; Text = 'Bad'; Border = '' } }
    CategoryCombo       = @{ Label = 'Category list'; Colors = & $button }
    ModelCombo          = @{ Label = 'Model list'; Colors = & $button }
    NewModelBtn         = @{ Label = '+ Model button'; Colors = & $button }
    RephraseBtn         = @{ Label = 'Rephrase button'; Colors = & $button }
    EnhanceBtn          = @{ Label = 'Master Prompter button'; Colors = @{ Background = ''; Text = '' } }
    CopyBtn             = @{ Label = 'Copy button'; Colors = & $button }
    OtherAppLabel       = @{ Label = '"From other app" label'; Colors = @{ Text = 'Good' } }
    ExternalRephraseBtn = @{ Label = 'Other app: Rephrase'; Colors = & $button }
    ExternalEnhanceBtn  = @{ Label = 'Other app: Master Prompt'; Colors = & $button }
    PutBackBtn          = @{ Label = 'Copy Back to App button'; Colors = & $button }
    EdgeTab             = @{ Label = 'Side tab'; Colors = & $button }
    TabPinBtn           = @{ Label = 'Side tab pin'; Colors = @{ Background = 'Window'; Text = 'Bad' } }
}
$script:PartProperties = [ordered]@{
    Background = [System.Windows.Controls.Border]::BackgroundProperty
    Text       = [System.Windows.Documents.TextElement]::ForegroundProperty
    Border     = [System.Windows.Controls.Border]::BorderBrushProperty
}

function New-Brush {
    param([string]$Hex)
    $brush = New-Object System.Windows.Media.SolidColorBrush([System.Windows.Media.ColorConverter]::ConvertFromString($Hex))
    $brush.Freeze()
    return $brush
}

# Gives one part its custom colour, or its theme colour when it has none
function Update-Part {
    param([string]$Name, [string]$Kind)
    $element = $script:Window.FindName($Name)
    $property = $script:PartProperties[$Kind]
    $custom = $script:Config.customColors["$Name.$Kind"]
    $key = $script:Parts[$Name].Colors[$Kind]
    if ($script:Config.customColorsOn -and $custom) { $element.SetValue($property, [System.Windows.Media.Brush](New-Brush $custom)) }
    elseif ($key) { $element.SetResourceReference($property, "T.$key") }
    else { $element.ClearValue($property) }
}

function Set-PartDefault {
    param([string]$Name, [string]$Kind, [string]$Key)
    $script:Parts[$Name].Colors[$Kind] = $Key
    Update-Part $Name $Kind
}

# The casts matter: WPF rejects the wrapper PowerShell puts around function results
function Update-Theme {
    $colors = $script:Themes[$script:Config.theme]
    for ($i = 0; $i -lt $script:ThemeKeys.Count; $i++) { $script:Window.Resources["T.$($script:ThemeKeys[$i])"] = [System.Windows.Media.Brush](New-Brush $colors[$i]) }
    # White snow cannot be seen on a light window
    $script:Window.Resources['T.Snow'] = [System.Windows.Media.Brush](New-Brush $(if (Test-LightTheme $script:Config.theme) { $colors[6] } else { '#FFFFFF' }))
    foreach ($name in $script:Parts.Keys) {
        foreach ($kind in @($script:Parts[$name].Colors.Keys)) { Update-Part $name $kind }
    }
}
Update-Theme

# True when a point, in WPF units, is on any connected screen
function Test-OnScreen {
    param([double]$X, [double]$Y)
    $scale = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width / [System.Windows.SystemParameters]::PrimaryScreenWidth
    $point = New-Object System.Drawing.Point([int]($X * $scale), [int]($Y * $scale))
    return [bool]([System.Windows.Forms.Screen]::AllScreens | Where-Object { $_.WorkingArea.Contains($point) })
}

# Restore window size & position
$workArea = [System.Windows.SystemParameters]::WorkArea
$script:Window.Width = [math]::Max($script:Window.MinWidth, [double]$script:Config.window.width)
$script:Window.Height = [math]::Max($script:Window.MinHeight, [double]$script:Config.window.height)
if ($null -ne $script:Config.window.left -and $null -ne $script:Config.window.top) {
    $l = [double]$script:Config.window.left
    $t = [double]$script:Config.window.top
    if (-not (Test-OnScreen ($l + $script:Window.Width / 2) ($t + 30))) {
        $l = $workArea.Left + ($workArea.Width - $script:Window.Width) / 2
        $t = $workArea.Bottom - $script:Window.Height - 48
    }
    $script:Window.Left = $l
    $script:Window.Top = $t
} else {
    $script:Window.Left = $workArea.Left + ($workArea.Width - $script:Window.Width) / 2
    $script:Window.Top = $workArea.Bottom - $script:Window.Height - 48
}

function Set-Status {
    param([string]$Text, [string]$Tone = 'default', [int]$ResetAfterMs = 0)
    if ($script:StatusResetTimer) { $script:StatusResetTimer.Stop(); $script:StatusResetTimer = $null }
    $script:StatusHint.Text = $Text
    $script:StatusHint.ToolTip = $Text
    $bc = New-Object System.Windows.Media.BrushConverter
    switch ($Tone) {
        'working' { $script:StatusDot.Background = $bc.ConvertFromString('#A1A7B3'); $script:CardBorder.BorderBrush = $bc.ConvertFromString('#525662') }
        'ok'      { $script:StatusDot.Background = $bc.ConvertFromString('#59D6A0'); Update-Part 'CardBorder' 'Border' }
        'warn'    { $script:StatusDot.Background = $bc.ConvertFromString('#FBBF24'); $script:CardBorder.BorderBrush = $bc.ConvertFromString('#5B4C2A') }
        'error'   { $script:StatusDot.Background = $bc.ConvertFromString('#F87171'); $script:CardBorder.BorderBrush = $bc.ConvertFromString('#5E3135') }
        default   { $script:StatusDot.Background = $bc.ConvertFromString('#59D6A0'); Update-Part 'CardBorder' 'Border' }
    }
    if ($ResetAfterMs -gt 0) {
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromMilliseconds($ResetAfterMs)
        $t.Add_Tick({
            param($s, $e)
            $s.Stop()
            if (-not $script:IsBusy) {
                $script:StatusHint.Text = ''
                $bc2 = New-Object System.Windows.Media.BrushConverter
                $script:StatusDot.Background = $bc2.ConvertFromString('#59D6A0')
                Update-Part 'CardBorder' 'Border'
            }
        })
        $script:StatusResetTimer = $t
        $t.Start()
    }
}

function Sync-PinUI {
    $script:Window.Topmost = [bool]$script:Config.pinned
    if ($script:Config.pinned) {
        $state = 'Pinned: stays on top of other windows. Click to unpin.'
        Set-PartDefault 'PinBtn' 'Text' 'Good'
    } else {
        $state = 'Not pinned: other windows can cover it. Click to pin.'
        Set-PartDefault 'PinBtn' 'Text' 'Bad'
    }
    $script:PinBtn.ToolTip = $state
    [System.Windows.Automation.AutomationProperties]::SetName($script:PinBtn, $state)
}

function Sync-AssistUI {
    if ($script:AssistHideTimer) { $script:AssistHideTimer.Stop(); $script:AssistHideTimer = $null }
    $duration = [TimeSpan]::FromMilliseconds(190)
    if ($script:AssistVisible) {
        $script:AssistPanel.Visibility = 'Visible'
        $script:AssistPanel.Opacity = 0
        $script:AssistPanel.RenderTransformOrigin = New-Object System.Windows.Point(0.5, 0.5)
        $scale = New-Object System.Windows.Media.ScaleTransform(0.97, 0.97)
        $script:AssistPanel.RenderTransform = $scale
        $fadeIn = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 1, $duration)
        $scaleIn = New-Object System.Windows.Media.Animation.DoubleAnimation(0.97, 1, $duration)
        $script:AssistPanel.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeIn)
        $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $scaleIn)
        $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $scaleIn)
    } elseif ($script:AssistPanel.Visibility -eq 'Visible') {
        $fadeOut = New-Object System.Windows.Media.Animation.DoubleAnimation(1, 0, $duration)
        $scaleOut = New-Object System.Windows.Media.Animation.DoubleAnimation(1, 0.97, $duration)
        $script:AssistPanel.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeOut)
        if ($script:AssistPanel.RenderTransform -is [System.Windows.Media.ScaleTransform]) {
            $script:AssistPanel.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $scaleOut)
            $script:AssistPanel.RenderTransform.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $scaleOut)
        }
        $script:AssistHideTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:AssistHideTimer.Interval = [TimeSpan]::FromMilliseconds(200)
        $script:AssistHideTimer.Add_Tick({
            param($sender, $eventArgs)
            $sender.Stop()
            $script:AssistPanel.Visibility = 'Collapsed'
            $script:AssistPanel.Opacity = 1
            $script:AssistPanel.RenderTransform = $null
            $script:AssistHideTimer = $null
        })
        $script:AssistHideTimer.Start()
    }
    Set-PartDefault 'AssistToggleBtn' 'Text' $(if ($script:AssistVisible) { 'Accent' } else { 'Muted' })
}

function Update-SnowClip {
    if (-not $script:SnowCanvas) { return }
    $w = [math]::Max(1.0, $script:CardBorder.ActualWidth)
    $h = [math]::Max(1.0, $script:CardBorder.ActualHeight)
    $geom = New-Object System.Windows.Media.RectangleGeometry(
        (New-Object System.Windows.Rect(0, 0, $w, $h)), 16, 16
    )
    $script:SnowCanvas.Clip = $geom
}

function Initialize-SnowFlakes {
    $script:SnowCanvas.Children.Clear()
    $script:SnowFlakes.Clear()
    $w = [math]::Max(200.0, $script:CardBorder.ActualWidth)
    $h = [math]::Max(120.0, $script:CardBorder.ActualHeight)
    $flakeCount = 34
    for ($i = 0; $i -lt $flakeCount; $i++) {
        $size = 1.6 + ($script:SnowRng.NextDouble() * 3.0)
        $opacity = 0.22 + ($script:SnowRng.NextDouble() * 0.50)
        $ellipse = New-Object System.Windows.Shapes.Ellipse
        $ellipse.Width = $size
        $ellipse.Height = $size
        $ellipse.SetResourceReference([System.Windows.Shapes.Shape]::FillProperty, 'T.Snow')
        $ellipse.Opacity = $opacity
        $ellipse.IsHitTestVisible = $false
        $x = $script:SnowRng.NextDouble() * $w
        $y = $script:SnowRng.NextDouble() * $h
        [System.Windows.Controls.Canvas]::SetLeft($ellipse, $x)
        [System.Windows.Controls.Canvas]::SetTop($ellipse, $y)
        $script:SnowCanvas.Children.Add($ellipse) | Out-Null
        $script:SnowFlakes.Add([pscustomobject]@{
            Shape  = $ellipse
            X      = $x
            Y      = $y
            Size   = $size
            SpeedY = 0.45 + ($script:SnowRng.NextDouble() * 1.15)
            Drift  = 0.18 + ($script:SnowRng.NextDouble() * 0.45)
            Offset = $script:SnowRng.NextDouble() * [math]::PI * 2.0
        })
    }
    Update-SnowClip
}

function Step-Snow {
    if (-not $script:SnowEnabled -or $script:SnowFlakes.Count -eq 0) { return }
    $w = [math]::Max(200.0, $script:CardBorder.ActualWidth)
    $h = [math]::Max(120.0, $script:CardBorder.ActualHeight)
    $script:SnowPhase += 0.045
    foreach ($f in $script:SnowFlakes) {
        $f.Y += $f.SpeedY
        $f.X += [math]::Sin($script:SnowPhase + $f.Offset) * $f.Drift
        if ($f.Y -gt ($h + $f.Size)) {
            $f.Y = -$f.Size
            $f.X = $script:SnowRng.NextDouble() * $w
        }
        if ($f.X -lt -$f.Size) { $f.X = $w + $f.Size }
        elseif ($f.X -gt ($w + $f.Size)) { $f.X = -$f.Size }
        [System.Windows.Controls.Canvas]::SetLeft($f.Shape, $f.X)
        [System.Windows.Controls.Canvas]::SetTop($f.Shape, $f.Y)
    }
}

function Stop-Snow {
    if ($script:SnowTimer) {
        $script:SnowTimer.Stop()
        $script:SnowTimer = $null
    }
    if ($script:SnowCanvas) {
        $script:SnowCanvas.Visibility = 'Collapsed'
        $script:SnowCanvas.Children.Clear()
    }
    $script:SnowFlakes.Clear()
}

function Sync-SnowUI {
    if ($script:SnowEnabled) {
        Set-PartDefault 'SnowToggleBtn' 'Text' 'Accent'
        Set-PartDefault 'SnowToggleBtn' 'Background' 'Border'
        $script:SnowToggleBtn.SetValue([System.Windows.Automation.AutomationProperties]::ItemStatusProperty, 'Snow On')
        $script:SnowCanvas.Visibility = 'Visible'
        if ($script:SnowFlakes.Count -eq 0) { Initialize-SnowFlakes }
        if (-not $script:SnowTimer) {
            $st = New-Object System.Windows.Threading.DispatcherTimer
            $st.Interval = [TimeSpan]::FromMilliseconds(33) # ~30 FPS, stopped completely when off
            $st.Add_Tick({ Step-Snow })
            $script:SnowTimer = $st
            $st.Start()
        }
    } else {
        Set-PartDefault 'SnowToggleBtn' 'Text' 'Muted'
        Set-PartDefault 'SnowToggleBtn' 'Background' ''
        $script:SnowToggleBtn.SetValue([System.Windows.Automation.AutomationProperties]::ItemStatusProperty, 'Snow Off')
        Stop-Snow
    }
}

function Sync-ActionButtonUI {
    $active = Get-ActiveModel
    $script:ProcessingProgress.Visibility = 'Collapsed'
    if ($script:IsBusy) {
        $script:EnhanceLabel.Text = 'Processing...'
        $script:EnhanceArrow.Visibility = 'Collapsed'
        $script:ProcessingProgress.Visibility = 'Visible'
        $script:EnhanceBtn.IsEnabled = $false
        $script:RephraseBtn.IsEnabled = $false
        $script:ExternalRephraseBtn.IsEnabled = $false
        $script:ExternalEnhanceBtn.IsEnabled = $false
        $script:PutBackBtn.IsEnabled = $false
        $script:ClearBtn.IsEnabled = $false
        $script:UndoBtn.IsEnabled = $false
        $script:RedoBtn.IsEnabled = $false
        return
    }
    $script:EnhanceBtn.IsEnabled = $true
    $script:RephraseBtn.IsEnabled = $true
    $script:ExternalRephraseBtn.IsEnabled = $true
    $script:ExternalEnhanceBtn.IsEnabled = $true
    $script:PutBackBtn.IsEnabled = ($null -ne $script:ExternalTarget)
    if ($script:ExternalTarget) { $script:PutBackBtn.ToolTip = "Replaces the original text in $($script:ExternalTarget.Name) with the text above." }
    $script:ClearBtn.IsEnabled = $true
    $script:UndoBtn.IsEnabled = ($script:UndoStack.Count -gt 0)
    $script:RedoBtn.IsEnabled = ($script:RedoStack.Count -gt 0)
    if (-not $active) {
        $script:EnhanceLabel.Text = 'Connect Model'
        $script:EnhanceArrow.Visibility = 'Collapsed'
        $script:PromptBox.IsReadOnly = $false
        $script:PlaceholderText.Text = 'Write a draft, then connect a provider to enhance it.'
        return
    }
    $script:PromptBox.IsReadOnly = $false
    $script:PlaceholderText.Text = 'Write a rough prompt. Add details, constraints, or the outcome you want.'
    $script:EnhanceArrow.Visibility = 'Visible'
    $script:EnhanceLabel.Text = 'Master Prompter'
}

function Find-DescendantScrollViewer {
    param([System.Windows.DependencyObject]$Element)
    if ($Element -is [System.Windows.Controls.ScrollViewer]) { return $Element }
    $count = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($Element)
    for ($i = 0; $i -lt $count; $i++) {
        $found = Find-DescendantScrollViewer ([System.Windows.Media.VisualTreeHelper]::GetChild($Element, $i))
        if ($found) { return $found }
    }
    return $null
}

function Start-SmoothPromptScroll {
    if (-not $script:PromptScrollViewer) { return }
    if (-not $script:PromptScrollTimer) {
        $script:PromptScrollTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:PromptScrollTimer.Interval = [TimeSpan]::FromMilliseconds(16)
        $script:PromptScrollTimer.Add_Tick({
            if (-not $script:PromptScrollViewer) {
                $script:PromptScrollTimer.Stop()
                return
            }
            $current = $script:PromptScrollViewer.VerticalOffset
            $remaining = $script:PromptScrollTarget - $current
            if ([math]::Abs($remaining) -lt 0.75) {
                $script:PromptScrollViewer.ScrollToVerticalOffset($script:PromptScrollTarget)
                $script:PromptScrollTimer.Stop()
            } else {
                $script:PromptScrollViewer.ScrollToVerticalOffset($current + ($remaining * 0.28))
            }
        })
    }
    if (-not $script:PromptScrollTimer.IsEnabled) { $script:PromptScrollTimer.Start() }
}

function Show-DoneGlow {
    $pulse = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 1, [TimeSpan]::FromMilliseconds(700))
    $pulse.AutoReverse = $true
    $pulse.FillBehavior = 'Stop'
    $script:DoneGlow.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $pulse)
}

function Save-DraftText {
    try { [System.IO.File]::WriteAllText($script:DraftPath, [string]$script:PromptBox.Text, $script:Utf8NoBom) } catch { }
}

function Load-DraftText {
    if (Test-Path $script:DraftPath) {
        try {
            $t = [System.IO.File]::ReadAllText($script:DraftPath, [System.Text.Encoding]::UTF8)
            if ($t) {
                $script:PromptBox.Text = $t
                $script:PromptBox.CaretIndex = $t.Length
                $script:PlaceholderText.Visibility = 'Collapsed'
            }
        } catch { }
    }
}

function Insert-SnippetIntoDraft {
    param([string]$Snippet)
    if ([string]::IsNullOrWhiteSpace($Snippet)) { return }
    $cur = $script:PromptBox.Text
    if ([string]::IsNullOrWhiteSpace($cur)) {
        $script:PromptBox.Text = $Snippet
    } elseif ($cur.EndsWith("`n") -or $cur.EndsWith(' ')) {
        $script:PromptBox.Text = "$cur$Snippet"
    } else {
        $script:PromptBox.Text = "$cur`r`n$Snippet"
    }
    $script:PromptBox.CaretIndex = $script:PromptBox.Text.Length
    $script:PromptBox.Focus() | Out-Null
}

function Update-SuggestionPanel {
    $cat = Get-ActiveCategory
    $script:IntentLabel.Text = Detect-LocalIntent -DraftText $script:PromptBox.Text -Category $cat
    $script:SuggestionChips.Children.Clear()
    if (-not $cat) { return }

    $chipStyle = $script:Window.FindResource('ChipBtn')

    # Template snippet chips (slightly brighter accent border)
    foreach ($tpl in @($cat.templates)) {
        $btn = New-Object System.Windows.Controls.Button
        $btn.Style = $chipStyle
        $btn.Content = "+ $($tpl.label)"
        $btn.ToolTip = "Insert snippet: $($tpl.text)"
        $btn.Tag = [string]$tpl.text
        $btn.Add_Click({
            param($s, $e)
            Insert-SnippetIntoDraft -Snippet ([string]$s.Tag)
            Set-Status -Text 'Snippet added' -Tone 'ok' -ResetAfterMs 1200
        })
        $script:SuggestionChips.Children.Add($btn) | Out-Null
    }

    # Clarifying question chips
    $qCount = 0
    foreach ($q in @($cat.intentQuestions)) {
        if ($qCount -ge 3) { break }
        $btn = New-Object System.Windows.Controls.Button
        $btn.Style = $chipStyle
        $shortQ = if ($q.Length -gt 38) { $q.Substring(0, 37) + '…' } else { $q }
        $btn.Content = "? $shortQ"
        $btn.ToolTip = "Add prompt cue: $q"
        $btn.Tag = [string]$q
        $btn.Add_Click({
            param($s, $e)
            $cue = [string]$s.Tag
            $cleanCue = $cue.TrimEnd('?')
            Insert-SnippetIntoDraft -Snippet "[${cleanCue}: ]"
        })
        $script:SuggestionChips.Children.Add($btn) | Out-Null
        $qCount++
    }
}

function Populate-CategoryCombo {
    $script:SuppressCategoryChange = $true
    try {
        $script:CategoryCombo.Items.Clear()
        $selIdx = 0
        for ($i = 0; $i -lt @($script:CategoriesData.categories).Count; $i++) {
            $c = $script:CategoriesData.categories[$i]
            $item = New-Object System.Windows.Controls.ComboBoxItem
            $item.Content = [string]$c.name
            $item.Tag = "cat|$($c.id)"
            $item.ToolTip = [string]$c.description
            $script:CategoryCombo.Items.Add($item) | Out-Null
            if ($c.id -eq $script:Config.activeCategoryId) { $selIdx = $i }
        }
        $sep = New-Object System.Windows.Controls.Separator
        $sep.SetResourceReference([System.Windows.Controls.Control]::BackgroundProperty, 'T.Border')
        $sep.Margin = New-Object System.Windows.Thickness(4, 3, 4, 3)
        $script:CategoryCombo.Items.Add($sep) | Out-Null

        $createItem = New-Object System.Windows.Controls.ComboBoxItem
        $createItem.Content = '+ Create New...'
        $createItem.Tag = 'action|create'
        $script:CategoryCombo.Items.Add($createItem) | Out-Null

        $manageItem = New-Object System.Windows.Controls.ComboBoxItem
        $manageItem.Content = 'Manage Categories...'
        $manageItem.Tag = 'action|manage'
        $script:CategoryCombo.Items.Add($manageItem) | Out-Null

        if ($script:CategoryCombo.Items.Count -gt 0) { $script:CategoryCombo.SelectedIndex = $selIdx }
    } finally {
        $script:SuppressCategoryChange = $false
    }
}

function Populate-ModelCombo {
    $script:SuppressModelChange = $true
    try {
        $script:ModelCombo.Items.Clear()
        $models = @($script:Config.models)
        $selIdx = -1
        for ($i = 0; $i -lt $models.Count; $i++) {
            $m = $models[$i]
            $meta = $script:Providers[$m.provider]
            $label = [string]$m.displayName
            if ($meta.NeedsKey) {
                $check = Unprotect-ApiKey ([string]$m.apiKeyEncrypted)
                if ($check.Corrupt -or -not $check.Ok) { $label = "$label (re-enter key)" }
            }
            $item = New-Object System.Windows.Controls.ComboBoxItem
            $item.Content = $label
            $item.Tag = "model|$($m.id)"
            $item.ToolTip = "$($meta.Label): $($m.modelName)"
            $idx = $script:ModelCombo.Items.Add($item)
            if ($m.id -eq $script:Config.activeModelId) { $selIdx = $idx }
        }
        if ($models.Count -gt 0) {
            $sep = New-Object System.Windows.Controls.Separator
            $sep.SetResourceReference([System.Windows.Controls.Control]::BackgroundProperty, 'T.Border')
            $sep.Margin = New-Object System.Windows.Thickness(4, 3, 4, 3)
            $script:ModelCombo.Items.Add($sep) | Out-Null
        }
        $addItem = New-Object System.Windows.Controls.ComboBoxItem
        $addItem.Content = '+ Add model...'
        $addItem.Tag = 'action|newmodel'
        $script:ModelCombo.Items.Add($addItem) | Out-Null

        if ($selIdx -ge 0) { $script:ModelCombo.SelectedIndex = $selIdx }
        elseif ($models.Count -gt 0) {
            $script:Config.activeModelId = $models[0].id
            Save-Config
            $script:ModelCombo.SelectedIndex = 0
        }
    } finally {
        $script:SuppressModelChange = $false
    }
    Sync-ActionButtonUI
}

# -------- MODAL 1: Add / Edit Model (also used for First-Launch onboarding) --------
function Open-ModelModal {
    param([switch]$IsFirstLaunch, [string]$EditModelId = '')

    $existing = $null
    if ($EditModelId) {
        foreach ($m in @($script:Config.models)) {
            if ($m.id -eq $EditModelId) { $existing = $m; break }
        }
    }

    $titleText = if ($existing) { "Edit Model — $($existing.displayName)" } elseif ($IsFirstLaunch) { 'Connect Your First Model' } else { 'Add a Model' }
    $saveText = if ($existing) { 'Save changes' } elseif ($IsFirstLaunch) { 'Save & Start' } else { 'Save Model' }
    $subtitle = if ($IsFirstLaunch) {
        'Master Prompter needs one connected model. Your API key is stored encrypted on this PC and only sent to the provider you choose.'
    } else {
        'Choose a provider and enter its API key once. After that, you can switch models from the list in the main window.'
    }

    $titleXml = [System.Security.SecurityElement]::Escape($titleText)
    $saveXml = [System.Security.SecurityElement]::Escape($saveText)
    $subtitleXml = [System.Security.SecurityElement]::Escape($subtitle)

    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$titleXml" Width="480" Height="600"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#16171B" Foreground="#ECEEF2" Topmost="True" FontFamily="Segoe UI">
    <Window.Resources>
$($script:SharedDarkStyles)
    </Window.Resources>
    <ScrollViewer VerticalScrollBarVisibility="Auto">
        <StackPanel Margin="22,18,22,18">
            <TextBlock Text="$titleXml" FontSize="17" FontWeight="SemiBold" Foreground="#FFFFFF"/>
            <TextBlock Text="$subtitleXml" Foreground="#8E939E" FontSize="12" Margin="0,4,0,4" TextWrapping="Wrap"/>

            <TextBlock Text="PROVIDER" Style="{StaticResource Label}"/>
            <ComboBox x:Name="ProviderCombo" Style="{StaticResource DarkCombo}"/>
            <StackPanel Orientation="Horizontal" Margin="0,6,0,0">
                <TextBlock x:Name="ProviderHint" Text="Get an API key:" Foreground="#8E939E" FontSize="11.5" VerticalAlignment="Center"/>
                <Button x:Name="GetKeyBtn" Content="Open page ↗" Style="{StaticResource GhostBtn}" Padding="8,3" FontSize="11" Margin="8,0,0,0"/>
            </StackPanel>

            <StackPanel x:Name="ApiKeyPanel">
                <TextBlock Text="API KEY (stored encrypted on this PC)" Style="{StaticResource Label}"/>
                <PasswordBox x:Name="KeyBox" Background="#202227" Foreground="#ECEEF2" BorderBrush="#32353D" BorderThickness="1" Padding="9,7" FontSize="12.5" CaretBrush="#ECEEF2"/>
            </StackPanel>

            <StackPanel x:Name="OllamaPanel" Visibility="Collapsed">
                <TextBlock Text="SERVER URL" Style="{StaticResource Label}"/>
                <TextBox x:Name="BaseUrlBox" Style="{StaticResource Input}" Text="http://localhost:11434"/>
            </StackPanel>

            <TextBlock Text="MODEL NAME" Style="{StaticResource Label}"/>
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <ComboBox x:Name="ModelNameCombo" Grid.Column="0" Style="{StaticResource DarkEditableCombo}" IsEditable="True" Margin="0,0,8,0"/>
                <Button x:Name="FetchBtn" Grid.Column="1" Content="↻ Fetch Models" Style="{StaticResource GhostBtn}"/>
            </Grid>

            <TextBlock Text="NAME IN YOUR LIST (optional)" Style="{StaticResource Label}"/>
            <TextBox x:Name="DisplayBox" Style="{StaticResource Input}"/>

            <TextBlock Text="Fine-tuning: you can leave these as they are." Foreground="#8E939E" FontSize="12" Margin="0,16,0,0"/>
            <Grid Margin="0,6,0,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="12"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <StackPanel Grid.Column="0">
                    <TextBlock Text="CREATIVITY (0 exact, 1.5 free)" Foreground="#8E939E" FontSize="11" FontWeight="SemiBold" Margin="0,0,0,4"/>
                    <TextBox x:Name="TempBox" Style="{StaticResource Input}" Text="0.35"/>
                </StackPanel>
                <StackPanel Grid.Column="2">
                    <TextBlock Text="LONGEST ANSWER (tokens)" Foreground="#8E939E" FontSize="11" FontWeight="SemiBold" Margin="0,0,0,4"/>
                    <TextBox x:Name="MaxTokBox" Style="{StaticResource Input}" Text="4096"/>
                </StackPanel>
            </Grid>

            <Border x:Name="WarnBanner" Visibility="Collapsed" Background="#2C2515" BorderBrush="#6E5722" BorderThickness="1" CornerRadius="8" Padding="10,7" Margin="0,12,0,0">
                <TextBlock x:Name="WarnText" Foreground="#FBBF24" FontSize="11.5" TextWrapping="Wrap"/>
            </Border>

            <StackPanel Orientation="Horizontal" Margin="0,16,0,0" HorizontalAlignment="Right">
                <Button x:Name="TestBtn" Content="Test Connection" Style="{StaticResource GhostBtn}" Margin="0,0,8,0"/>
                <Button x:Name="CancelBtn" Content="Cancel" Style="{StaticResource GhostBtn}" Margin="0,0,8,0"/>
                <Button x:Name="SaveBtn" Content="$saveXml" Style="{StaticResource PrimaryBtn}"/>
            </StackPanel>

            <TextBlock x:Name="StatusText" Text="" FontSize="11.5" Foreground="#8E939E" Margin="0,10,0,0" TextWrapping="Wrap"/>
        </StackPanel>
    </ScrollViewer>
</Window>
"@

    $sw = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader($xaml)))
    $sw.Owner = $script:Window
    if ($script:WpfAppIcon) { $sw.Icon = $script:WpfAppIcon }

    $script:ModelModalUI = @{
        Window         = $sw
        ExistingId     = if ($existing) { $existing.id } else { '' }
        ProviderCombo  = $sw.FindName('ProviderCombo')
        ProviderHint   = $sw.FindName('ProviderHint')
        GetKeyBtn      = $sw.FindName('GetKeyBtn')
        ApiKeyPanel    = $sw.FindName('ApiKeyPanel')
        KeyBox         = $sw.FindName('KeyBox')
        OllamaPanel    = $sw.FindName('OllamaPanel')
        BaseUrlBox     = $sw.FindName('BaseUrlBox')
        ModelNameCombo = $sw.FindName('ModelNameCombo')
        FetchBtn       = $sw.FindName('FetchBtn')
        DisplayBox     = $sw.FindName('DisplayBox')
        TempBox        = $sw.FindName('TempBox')
        MaxTokBox      = $sw.FindName('MaxTokBox')
        WarnBanner     = $sw.FindName('WarnBanner')
        WarnText       = $sw.FindName('WarnText')
        TestBtn        = $sw.FindName('TestBtn')
        CancelBtn      = $sw.FindName('CancelBtn')
        SaveBtn        = $sw.FindName('SaveBtn')
        StatusText     = $sw.FindName('StatusText')
        Saved          = $false
        SuppressSync   = $false
    }

    $pKeys = @($script:Providers.Keys)
    $selP = 0
    for ($i = 0; $i -lt $pKeys.Count; $i++) {
        $pk = $pKeys[$i]
        $item = New-Object System.Windows.Controls.ComboBoxItem
        $item.Content = $script:Providers[$pk].Label
        $item.Tag = $pk
        $script:ModelModalUI.ProviderCombo.Items.Add($item) | Out-Null
        if ($existing -and $pk -eq $existing.provider) { $selP = $i }
    }
    $script:ModelModalUI.ProviderCombo.SelectedIndex = $selP
    if ($existing) {
        $script:ModelModalUI.ProviderCombo.IsEnabled = $false
        $script:ModelModalUI.DisplayBox.Text = [string]$existing.displayName
        $script:ModelModalUI.TempBox.Text = [string]$existing.settings.temperature
        $script:ModelModalUI.MaxTokBox.Text = [string]$existing.settings.maxOutputTokens
        if ($existing.baseUrl) { $script:ModelModalUI.BaseUrlBox.Text = [string]$existing.baseUrl }
        if ($script:Providers[$existing.provider].NeedsKey) {
            $u = Unprotect-ApiKey ([string]$existing.apiKeyEncrypted)
            if ($u.Ok) { $script:ModelModalUI.KeyBox.Password = $u.Key }
        }
    }

    $syncProv = {
        $ui = $script:ModelModalUI
        if (-not $ui -or -not $ui.ProviderCombo.SelectedItem) { return }
        $provId = [string]$ui.ProviderCombo.SelectedItem.Tag
        $meta = $script:Providers[$provId]
        $ui.WarnBanner.Visibility = 'Collapsed'
        if ($meta.NeedsKey) {
            $ui.ApiKeyPanel.Visibility = 'Visible'
            $ui.OllamaPanel.Visibility = 'Collapsed'
            $ui.ProviderHint.Text = 'Free/account API key:'
        } else {
            $ui.ApiKeyPanel.Visibility = 'Collapsed'
            $ui.OllamaPanel.Visibility = 'Visible'
            $ui.ProviderHint.Text = 'Install local Ollama server:'
        }
        $ui.ModelNameCombo.Items.Clear()
        foreach ($p in $meta.Presets) { $ui.ModelNameCombo.Items.Add($p) | Out-Null }
        $ui.ModelNameCombo.Text = if ($ui.ExistingId -and $existing) { [string]$existing.modelName } else { $meta.DefaultModel }
    }
    & $syncProv
    $script:ModelModalUI.ProviderCombo.Add_SelectionChanged($syncProv)

    $script:ModelModalUI.GetKeyBtn.Add_Click({
        $ui = $script:ModelModalUI
        $provId = [string]$ui.ProviderCombo.SelectedItem.Tag
        Start-Process $script:Providers[$provId].KeyUrl | Out-Null
    })

    $script:ModelModalUI.FetchBtn.Add_Click({
        $ui = $script:ModelModalUI
        $provId = [string]$ui.ProviderCombo.SelectedItem.Tag
        $bc = New-Object System.Windows.Media.BrushConverter
        $ui.StatusText.Foreground = $bc.ConvertFromString('#8E939E')
        $ui.StatusText.Text = "Fetching live models from $($script:Providers[$provId].Short)..."
        try {
            $ui.Window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
            # @() keeps a single model a list; without it, only the first letter of its name was used
            $models = @(Fetch-ProviderModels -Provider $provId -ApiKey $ui.KeyBox.Password.Trim() -BaseUrl $ui.BaseUrlBox.Text.Trim())
            if ($models.Count -eq 0) { $ui.StatusText.Text = 'No models returned.'; return }
            $prev = $ui.ModelNameCombo.Text
            $ui.ModelNameCombo.Items.Clear()
            foreach ($mn in $models) { $ui.ModelNameCombo.Items.Add($mn) | Out-Null }
            if ($prev -and ($models -contains $prev)) { $ui.ModelNameCombo.Text = $prev } else { $ui.ModelNameCombo.Text = $models[0] }
            $ui.StatusText.Foreground = $bc.ConvertFromString('#4ADE80')
            $ui.StatusText.Text = "Models found: $($models.Count)"
        } catch {
            $ui.StatusText.Foreground = $bc.ConvertFromString('#F87171')
            $ui.StatusText.Text = "Fetch failed: $($_.Exception.Message)"
        }
    })

    $script:ModelModalUI.TestBtn.Add_Click({
        $ui = $script:ModelModalUI
        $bc = New-Object System.Windows.Media.BrushConverter
        $provId = [string]$ui.ProviderCombo.SelectedItem.Tag
        $mName = $ui.ModelNameCombo.Text.Trim()
        $key = $ui.KeyBox.Password.Trim()
        $baseUrl = $ui.BaseUrlBox.Text.Trim()
        $fmt = Test-ApiKeyFormat -ProviderId $provId -PlainKey $key
        if (-not $fmt.Ok) {
            $ui.WarnText.Text = $fmt.Message
            $ui.WarnBanner.Visibility = 'Visible'
            return
        }
        if (-not $mName -or $mName -match '\s') {
            $ui.WarnText.Text = 'Enter or select a valid model ID (no spaces).'
            $ui.WarnBanner.Visibility = 'Visible'
            return
        }
        $ui.WarnBanner.Visibility = 'Collapsed'
        $ui.StatusText.Foreground = $bc.ConvertFromString('#8E939E')
        $ui.StatusText.Text = "Testing $($script:Providers[$provId].Short) · $mName..."
        $ui.Window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
        try {
            $res = & $script:CallAiScript $provId $key $mName $baseUrl 0.2 2048 'Rewrite in 1 crisp sentence. Output only the sentence.' 'make a button that improves my prompts'
            $ui.StatusText.Foreground = $bc.ConvertFromString('#4ADE80')
            $ui.StatusText.Text = "Connection OK! Sample: $res"
        } catch {
            $ui.StatusText.Foreground = $bc.ConvertFromString('#F87171')
            $ui.StatusText.Text = $_.Exception.Message
        }
    })

    $script:ModelModalUI.CancelBtn.Add_Click({
        $script:ModelModalUI.Window.Close()
    })

    $script:ModelModalUI.SaveBtn.Add_Click({
        $ui = $script:ModelModalUI
        $provId = [string]$ui.ProviderCombo.SelectedItem.Tag
        $meta = $script:Providers[$provId]
        $mName = $ui.ModelNameCombo.Text.Trim()
        $key = $ui.KeyBox.Password.Trim()
        $baseUrl = $ui.BaseUrlBox.Text.Trim()
        $display = $ui.DisplayBox.Text.Trim()

        # Validation
        if (-not $mName -or $mName -match '\s') {
            $ui.WarnText.Text = 'Enter or select a valid model ID (no spaces).'
            $ui.WarnBanner.Visibility = 'Visible'; return
        }
        $fmt = Test-ApiKeyFormat -ProviderId $provId -PlainKey $key
        if (-not $fmt.Ok) {
            $ui.WarnText.Text = $fmt.Message
            $ui.WarnBanner.Visibility = 'Visible'; return
        }
        if (-not $meta.NeedsKey) {
            $parsedUri = $null
            if (-not ([System.Uri]::TryCreate($baseUrl, [System.UriKind]::Absolute, [ref]$parsedUri)) -or ($parsedUri.Scheme -notin @('http', 'https'))) {
                $ui.WarnText.Text = 'Enter a valid Ollama URL, e.g. http://localhost:11434.'
                $ui.WarnBanner.Visibility = 'Visible'; return
            }
        }
        $temp = 0.35
        if (-not [double]::TryParse($ui.TempBox.Text.Trim().Replace(',', '.'), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$temp) -or $temp -lt 0.0 -or $temp -gt 1.5) {
            $ui.WarnText.Text = 'Creativity must be between 0 and 1.5.'
            $ui.WarnBanner.Visibility = 'Visible'; return
        }
        $maxTok = 4096
        if (-not [int]::TryParse($ui.MaxTokBox.Text.Trim(), [ref]$maxTok) -or $maxTok -lt 256 -or $maxTok -gt 16384) {
            $ui.WarnText.Text = 'Longest answer must be between 256 and 16384 tokens.'
            $ui.WarnBanner.Visibility = 'Visible'; return
        }

        # Duplicate check (provider + modelName)
        foreach ($em in @($script:Config.models)) {
            if ($ui.ExistingId -and $em.id -eq $ui.ExistingId) { continue }
            if ($em.provider.ToLowerInvariant() -eq $provId.ToLowerInvariant() -and $em.modelName.ToLowerInvariant() -eq $mName.ToLowerInvariant()) {
                $ui.WarnText.Text = "This model is already saved under $($meta.Short) ($mName). Choose it from the model list, or edit it in Settings."
                $ui.WarnBanner.Visibility = 'Visible'; return
            }
        }

        if (-not $display) { $display = "$($meta.Short) · $(Format-ShortModelName $mName)" }
        $newId = "${provId}::${mName}"
        $encKey = if ($meta.NeedsKey) { Protect-ApiKey $key } else { '' }
        $now = (Get-Date).ToUniversalTime().ToString('o')

        $record = [ordered]@{
            id              = $newId
            provider        = $provId
            modelName       = $mName
            displayName     = $display
            apiKeyEncrypted = $encKey
            baseUrl         = if ($meta.NeedsKey) { $null } else { $baseUrl }
            settings        = [ordered]@{ temperature = $temp; maxOutputTokens = $maxTok }
            lastTestedAt    = $null
            createdAt       = $now
        }

        $list = New-Object System.Collections.Generic.List[object]
        $replaced = $false
        foreach ($em in @($script:Config.models)) {
            if ($ui.ExistingId -and $em.id -eq $ui.ExistingId) {
                $record.createdAt = $em.createdAt
                $list.Add($record); $replaced = $true
            } else {
                $list.Add($em)
            }
        }
        if (-not $replaced) { $list.Add($record) }
        $script:Config.models = $list.ToArray()
        $script:Config.activeModelId = $newId
        Save-Config
        $ui.Saved = $true
        $ui.Window.Close()
    })

    $sw.ShowDialog() | Out-Null
    $wasSaved = $script:ModelModalUI.Saved
    $script:ModelModalUI = $null
    Populate-ModelCombo
    if ($wasSaved) {
        $am = Get-ActiveModel
        if ($am) { Set-Status -Text "Active: $($am.displayName)" -Tone 'ok' -ResetAfterMs 2200 }
    }
    return $wasSaved
}

# -------- MODAL 2: Create / Edit Category --------
function Open-CategoryModal {
    param([string]$EditCategoryId = '', [string]$FallbackCategoryId = '')

    $editing = if ($EditCategoryId) { Get-CategoryById $EditCategoryId } else { $null }
    $titleText = if ($editing) { "Edit Category — $($editing.name)" } else { 'Create New Category' }

    $catTitleXml = [System.Security.SecurityElement]::Escape($titleText)

    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="$catTitleXml" Width="500" Height="560"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#16171B" Foreground="#ECEEF2" Topmost="True" FontFamily="Segoe UI">
    <Window.Resources>
$($script:SharedDarkStyles)
    </Window.Resources>
    <ScrollViewer VerticalScrollBarVisibility="Auto">
        <StackPanel Margin="22,18,22,18">
            <TextBlock x:Name="ModalHeading" Text="$catTitleXml" FontSize="17" FontWeight="SemiBold" Foreground="#FFFFFF"/>
            <TextBlock Text="Define how Master Prompter analyzes intent and rewrites prompts in this category."
                       Foreground="#8E939E" FontSize="12" Margin="0,3,0,2" TextWrapping="Wrap"/>

            <TextBlock Text="CATEGORY NAME" Style="{StaticResource Label}"/>
            <TextBox x:Name="NameBox" Style="{StaticResource Input}" MaxLength="40"/>

            <!-- Non-blocking duplicate warning banner -->
            <Border x:Name="WarnBanner" Visibility="Collapsed" Background="#2C2515" BorderBrush="#6E5722" BorderThickness="1" CornerRadius="8" Padding="10,7" Margin="0,8,0,0">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock x:Name="WarnText" Grid.Column="0" Foreground="#FBBF24" FontSize="11.5" TextWrapping="Wrap" VerticalAlignment="Center"/>
                    <Button x:Name="EditExistingBtn" Grid.Column="1" Content="Edit existing" Style="{StaticResource GhostBtn}"
                            Padding="8,3" FontSize="11" Margin="8,0,0,0" Visibility="Collapsed"/>
                </Grid>
            </Border>

            <TextBlock Text="SHORT DESCRIPTION (optional tooltip)" Style="{StaticResource Label}"/>
            <TextBox x:Name="DescBox" Style="{StaticResource Input}" MaxLength="180"/>

            <TextBlock Text="REWRITING INSTRUCTIONS" Style="{StaticResource Label}"/>
            <TextBox x:Name="InstrBox" Style="{StaticResource Input}" AcceptsReturn="True" TextWrapping="Wrap" Height="96" VerticalScrollBarVisibility="Auto"/>

            <TextBlock Text="CLARIFYING QUESTIONS (optional, one per line)" Style="{StaticResource Label}"/>
            <TextBox x:Name="QuestionsBox" Style="{StaticResource Input}" AcceptsReturn="True" TextWrapping="Wrap" Height="64" VerticalScrollBarVisibility="Auto"/>

            <TextBlock Text="QUICK SNIPPETS (optional, format: Label | Snippet text)" Style="{StaticResource Label}"/>
            <TextBox x:Name="SnippetsBox" Style="{StaticResource Input}" AcceptsReturn="True" TextWrapping="Wrap" Height="64" VerticalScrollBarVisibility="Auto"/>

            <StackPanel Orientation="Horizontal" Margin="0,16,0,0" HorizontalAlignment="Right">
                <Button x:Name="CancelBtn" Content="Cancel" Style="{StaticResource GhostBtn}" Margin="0,0,8,0"/>
                <Button x:Name="SaveBtn" Content="Save Category" Style="{StaticResource PrimaryBtn}"/>
            </StackPanel>
        </StackPanel>
    </ScrollViewer>
</Window>
"@

    $sw = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader($xaml)))
    $sw.Owner = $script:Window
    if ($script:WpfAppIcon) { $sw.Icon = $script:WpfAppIcon }

    $script:CategoryModalUI = @{
        Window          = $sw
        EditId          = if ($editing) { [string]$editing.id } else { '' }
        DupExistingId   = ''
        ModalHeading    = $sw.FindName('ModalHeading')
        NameBox         = $sw.FindName('NameBox')
        WarnBanner      = $sw.FindName('WarnBanner')
        WarnText        = $sw.FindName('WarnText')
        EditExistingBtn = $sw.FindName('EditExistingBtn')
        DescBox         = $sw.FindName('DescBox')
        InstrBox        = $sw.FindName('InstrBox')
        QuestionsBox    = $sw.FindName('QuestionsBox')
        SnippetsBox     = $sw.FindName('SnippetsBox')
        CancelBtn       = $sw.FindName('CancelBtn')
        SaveBtn         = $sw.FindName('SaveBtn')
        SavedCatId      = ''
    }

    function Load-CategoryIntoModal([string]$cid) {
        $ui = $script:CategoryModalUI
        $c = Get-CategoryById $cid
        if (-not $c) { return }
        $ui.EditId = [string]$c.id
        $ui.ModalHeading.Text = "Edit Category — $($c.name)"
        $ui.Window.Title = "Edit Category — $($c.name)"
        $ui.NameBox.Text = [string]$c.name
        $ui.DescBox.Text = [string]$c.description
        $ui.InstrBox.Text = [string]$c.instruction
        $ui.QuestionsBox.Text = (@($c.intentQuestions) -join "`r`n")
        $snipLines = @()
        foreach ($tp in @($c.templates)) { $snipLines += "$($tp.label) | $($tp.text)" }
        $ui.SnippetsBox.Text = ($snipLines -join "`r`n")
        $ui.WarnBanner.Visibility = 'Collapsed'
        $ui.EditExistingBtn.Visibility = 'Collapsed'
    }

    if ($editing) { Load-CategoryIntoModal ([string]$editing.id) }

    $script:CategoryModalUI.NameBox.Add_TextChanged({
        $ui = $script:CategoryModalUI
        if (-not $ui) { return }
        $ui.WarnBanner.Visibility = 'Collapsed'
        $ui.EditExistingBtn.Visibility = 'Collapsed'
        $ui.DupExistingId = ''
    })

    $script:CategoryModalUI.EditExistingBtn.Add_Click({
        $ui = $script:CategoryModalUI
        if ($ui.DupExistingId) { Load-CategoryIntoModal $ui.DupExistingId }
    })

    $script:CategoryModalUI.CancelBtn.Add_Click({
        $script:CategoryModalUI.Window.Close()
    })

    $script:CategoryModalUI.SaveBtn.Add_Click({
        $ui = $script:CategoryModalUI
        $name = $ui.NameBox.Text.Trim()
        $desc = $ui.DescBox.Text.Trim()
        $instr = $ui.InstrBox.Text.Trim()

        if (-not $name -or $name.Length -gt 40) {
            $ui.WarnText.Text = 'Category name is required (1–40 characters).'
            $ui.EditExistingBtn.Visibility = 'Collapsed'
            $ui.WarnBanner.Visibility = 'Visible'; return
        }
        if ($name -match '[\x00-\x1F]') {
            $ui.WarnText.Text = 'Category name cannot contain control characters.'
            $ui.EditExistingBtn.Visibility = 'Collapsed'
            $ui.WarnBanner.Visibility = 'Visible'; return
        }
        # Duplicate check (case-insensitive)
        $norm = $name.ToLowerInvariant()
        foreach ($ec in @($script:CategoriesData.categories)) {
            if ($ui.EditId -and $ec.id -eq $ui.EditId) { continue }
            if ($ec.name.Trim().ToLowerInvariant() -eq $norm) {
                $ui.DupExistingId = [string]$ec.id
                $ui.WarnText.Text = "A category named '$($ec.name)' already exists. Edit the existing one instead?"
                $ui.EditExistingBtn.Visibility = 'Visible'
                $ui.WarnBanner.Visibility = 'Visible'; return
            }
        }
        if ($instr.Length -lt 10) {
            $ui.WarnText.Text = 'Please add at least a short rewriting instruction (10+ characters).'
            $ui.EditExistingBtn.Visibility = 'Collapsed'
            $ui.WarnBanner.Visibility = 'Visible'; return
        }

        $qs = @($ui.QuestionsBox.Text -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | Select-Object -First 6)
        $tpls = New-Object System.Collections.Generic.List[object]
        foreach ($line in ($ui.SnippetsBox.Text -split '\r?\n')) {
            $trimmed = $line.Trim()
            if (-not $trimmed) { continue }
            $parts = $trimmed -split '\|', 2
            if ($parts.Count -lt 2 -or -not $parts[0].Trim() -or -not $parts[1].Trim()) {
                $ui.WarnText.Text = "Each snippet line needs 'Label | Snippet text'."
                $ui.EditExistingBtn.Visibility = 'Collapsed'
                $ui.WarnBanner.Visibility = 'Visible'; return
            }
            $tpls.Add([ordered]@{ label = $parts[0].Trim(); text = $parts[1].Trim() })
        }

        $now = (Get-Date).ToUniversalTime().ToString('o')
        $catId = if ($ui.EditId) { $ui.EditId } else { New-SlugId $name }
        if (-not $ui.EditId) {
            $base = $catId; $n = 2
            while (Get-CategoryById $catId) { $catId = "$base-$n"; $n++ }
        }

        $newCat = [ordered]@{
            id              = $catId
            name            = $name
            isStarter       = if ($ui.EditId -and (Get-CategoryById $ui.EditId)) { [bool](Get-CategoryById $ui.EditId).isStarter } else { $false }
            description     = $desc
            instruction     = $instr
            intentQuestions = $qs
            templates       = $tpls.ToArray()
            createdAt       = $now
            updatedAt       = $now
        }

        $list = New-Object System.Collections.Generic.List[object]
        $updated = $false
        foreach ($ec in @($script:CategoriesData.categories)) {
            if ($ui.EditId -and $ec.id -eq $ui.EditId) {
                $newCat.createdAt = $ec.createdAt
                $list.Add($newCat); $updated = $true
            } else { $list.Add($ec) }
        }
        if (-not $updated) { $list.Add($newCat) }
        $script:CategoriesData.categories = $list.ToArray()
        Save-Categories
        $ui.SavedCatId = $catId
        $ui.Window.Close()
    })

    $sw.ShowDialog() | Out-Null
    $savedId = $script:CategoryModalUI.SavedCatId
    $script:CategoryModalUI = $null

    if ($savedId) {
        $script:Config.activeCategoryId = $savedId
        Save-Config
        Set-Status -Text "Category ready: $((Get-ActiveCategory).name)" -Tone 'ok' -ResetAfterMs 1800
    } elseif ($FallbackCategoryId -and (Get-CategoryById $FallbackCategoryId)) {
        $script:Config.activeCategoryId = $FallbackCategoryId
    }
    Populate-CategoryCombo
    Update-SuggestionPanel
}

# Asks before something is removed that Undo cannot bring back
function Confirm-Loss {
    param($Owner, [string]$Question)
    return ([System.Windows.MessageBox]::Show($Owner, $Question, 'Master Prompter', 'YesNo', 'Warning', 'No') -eq 'Yes')
}

# -------- MODAL 3: Manage Categories --------
function Open-ManageCategoriesModal {
    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Manage Categories" Width="460" Height="420"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#16171B" Foreground="#ECEEF2" Topmost="True" FontFamily="Segoe UI">
    <Window.Resources>
$($script:SharedDarkStyles)
    </Window.Resources>
    <Grid Margin="20,16,20,16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <StackPanel Grid.Row="0" Margin="0,0,0,10">
            <TextBlock Text="Manage Categories" FontSize="17" FontWeight="SemiBold" Foreground="#FFFFFF"/>
            <TextBlock Text="Edit starter or custom categories, delete custom ones, or reset starters." Foreground="#8E939E" FontSize="12" Margin="0,2,0,0"/>
        </StackPanel>
        <ListBox x:Name="CatList" Grid.Row="1" Background="#1D1F25" Foreground="#ECEEF2" BorderBrush="#32353D" BorderThickness="1" Padding="4"/>
        <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="0,12,0,0" HorizontalAlignment="Right">
            <Button x:Name="ResetBtn" Content="Reset starters" Style="{StaticResource GhostBtn}" Margin="0,0,8,0"/>
            <Button x:Name="DeleteBtn" Content="Delete" Style="{StaticResource DangerBtn}" Margin="0,0,8,0"/>
            <Button x:Name="EditBtn" Content="Edit" Style="{StaticResource GhostBtn}" Margin="0,0,8,0"/>
            <Button x:Name="NewBtn" Content="+ New" Style="{StaticResource PrimaryBtn}"/>
        </StackPanel>
    </Grid>
</Window>
"@
    $sw = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader($xaml)))
    $sw.Owner = $script:Window
    if ($script:WpfAppIcon) { $sw.Icon = $script:WpfAppIcon }
    $script:ManageCatUI = @{
        Window    = $sw
        CatList   = $sw.FindName('CatList')
        ResetBtn  = $sw.FindName('ResetBtn')
        DeleteBtn = $sw.FindName('DeleteBtn')
        EditBtn   = $sw.FindName('EditBtn')
        NewBtn    = $sw.FindName('NewBtn')
    }
    function Refresh-CatList {
        $ui = $script:ManageCatUI
        $ui.CatList.Items.Clear()
        foreach ($c in @($script:CategoriesData.categories)) {
            $li = New-Object System.Windows.Controls.ListBoxItem
            $tag = if ($c.isStarter) { 'starter' } else { 'custom' }
            $li.Content = "$($c.name)  ($tag)"
            $li.Tag = [string]$c.id
            $li.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
            $ui.CatList.Items.Add($li) | Out-Null
        }
        if ($ui.CatList.Items.Count -gt 0) { $ui.CatList.SelectedIndex = 0 }
    }
    Refresh-CatList

    $script:ManageCatUI.NewBtn.Add_Click({
        Open-CategoryModal -FallbackCategoryId $script:Config.activeCategoryId
        Refresh-CatList
    })
    $script:ManageCatUI.EditBtn.Add_Click({
        $sel = $script:ManageCatUI.CatList.SelectedItem
        if (-not $sel) { return }
        Open-CategoryModal -EditCategoryId ([string]$sel.Tag)
        Refresh-CatList
    })
    $script:ManageCatUI.DeleteBtn.Add_Click({
        $sel = $script:ManageCatUI.CatList.SelectedItem
        if (-not $sel) { return }
        $cid = [string]$sel.Tag
        $c = Get-CategoryById $cid
        if (-not $c) { return }
        if ($c.isStarter) {
            [System.Windows.Forms.MessageBox]::Show("Starter categories cannot be deleted (you can edit them or reset starters).", 'Master Prompter') | Out-Null
            return
        }
        if (-not (Confirm-Loss $script:ManageCatUI.Window "Delete the category '$($c.name)'?")) { return }
        $script:CategoriesData.categories = @(@($script:CategoriesData.categories) | Where-Object { $_.id -ne $cid })
        Save-Categories
        if ($script:Config.activeCategoryId -eq $cid) {
            $script:Config.activeCategoryId = $script:CategoriesData.categories[0].id
            Save-Config
        }
        Refresh-CatList
        Populate-CategoryCombo
        Update-SuggestionPanel
    })
    $script:ManageCatUI.ResetBtn.Add_Click({
        if (-not (Confirm-Loss $script:ManageCatUI.Window 'Reset the starter categories? Your changes to them will be lost. Your own categories stay.')) { return }
        $defaults = Get-DefaultCategoriesData
        $customs = @(@($script:CategoriesData.categories) | Where-Object { -not $_.isStarter })
        $script:CategoriesData.categories = @($defaults.categories) + $customs
        Save-Categories
        Refresh-CatList
        Populate-CategoryCombo
        Update-SuggestionPanel
    })

    $sw.ShowDialog() | Out-Null
    $script:ManageCatUI = $null
}

# -------- Theme and colors --------
function Get-PartColor {
    param([string]$Name, [string]$Kind)
    $brush = $script:Window.FindName($Name).GetValue($script:PartProperties[$Kind])
    if ($brush -is [System.Windows.Media.SolidColorBrush] -and $brush.Color.A -gt 0) { return $brush.Color }
    # A see-through button shows the window behind it
    return $script:Window.FindName('CardBorder').Background.Color
}

# Accepts #RRGGBB, RRGGBB, #RGB, rgb(1, 2, 3) and 1, 2, 3. Returns $null for anything else.
function ConvertTo-Color {
    param([string]$Text)
    $value = $Text.Trim()
    if ($value -match '^#?([0-9A-Fa-f]{3})$') { $value = -join ($matches[1].ToCharArray() | ForEach-Object { "$_$_" }) }
    if ($value -match '^#?([0-9A-Fa-f]{6})$') { return [System.Windows.Media.ColorConverter]::ConvertFromString("#$($matches[1])") }
    if ($value -match '^(?:rgb\()?\s*(\d{1,3})\s*[, ]\s*(\d{1,3})\s*[, ]\s*(\d{1,3})\s*\)?$') {
        $rgb = [int]$matches[1], [int]$matches[2], [int]$matches[3]
        if (($rgb | Measure-Object -Maximum).Maximum -le 255) { return [System.Windows.Media.Color]::FromRgb($rgb[0], $rgb[1], $rgb[2]) }
    }
    return $null
}

# Shows a colour in the wheel and the fields. $Skip is the field being typed in, which must not be rewritten.
function Show-PickerColor {
    param([System.Windows.Media.Color]$Color, $Skip)
    $ui = $script:ThemeUI
    $hsv = [MasterPrompterNative.Win32]::RgbToHsv($Color.R, $Color.G, $Color.B)
    # Grey and black have no hue or saturation of their own, so the marker stays where it was
    if ($hsv[2] -gt 0) { $ui.Sat = $hsv[1]; if ($hsv[1] -gt 0) { $ui.Hue = $hsv[0] } }
    $ui.Updating = $true
    $ui.Bright.Value = $hsv[2] * 100
    $ui.Swatch.Background = New-Object System.Windows.Media.SolidColorBrush($Color)
    foreach ($field in $ui.Hex, $ui.Red, $ui.Green, $ui.Blue) { $field.BorderBrush = New-Brush '#32353D' }
    if ($Skip -ne $ui.Hex) { $ui.Hex.Text = '#{0:X2}{1:X2}{2:X2}' -f $Color.R, $Color.G, $Color.B }
    if ($Skip -ne $ui.Red) { $ui.Red.Text = [string]$Color.R }
    if ($Skip -ne $ui.Green) { $ui.Green.Text = [string]$Color.G }
    if ($Skip -ne $ui.Blue) { $ui.Blue.Text = [string]$Color.B }
    $angle = $ui.Hue * [math]::PI / 180
    [System.Windows.Controls.Canvas]::SetLeft($ui.Marker, 90 + [math]::Cos($angle) * $ui.Sat * 90 - 7)
    [System.Windows.Controls.Canvas]::SetTop($ui.Marker, 90 + [math]::Sin($angle) * $ui.Sat * 90 - 7)
    $ui.Updating = $false
}

function Use-PickerColor {
    param([System.Windows.Media.Color]$Color, $Skip)
    $ui = $script:ThemeUI
    if (-not $script:Config.customColorsOn) { $script:Config.customColorsOn = $true; Update-Theme; Sync-ThemeButtons }
    $script:Config.customColors["$($ui.Part).$($ui.Kind)"] = '#{0:X2}{1:X2}{2:X2}' -f $Color.R, $Color.G, $Color.B
    Update-Part $ui.Part $ui.Kind
    Show-PickerColor $Color $Skip
}

function Select-Part {
    param([string]$Name, [string]$Kind = '')
    $ui = $script:ThemeUI
    $colors = $script:Parts[$Name].Colors
    if (-not $Kind -or -not $colors.ContainsKey($Kind)) { $Kind = @($script:PartProperties.Keys | Where-Object { $colors.ContainsKey($_) })[0] }
    $ui.Part = $Name
    $ui.Kind = $Kind
    $ui.Updating = $true
    $ui.PartList.SelectedIndex = @($script:Parts.Keys).IndexOf($Name)
    foreach ($option in $script:PartProperties.Keys) {
        $ui[$option].IsEnabled = $colors.ContainsKey($option)
        $ui[$option].IsChecked = ($option -eq $Kind)
    }
    $ui.Updating = $false
    Show-PickerColor (Get-PartColor $Name $Kind)
}

function Get-ActiveTheme { if ($script:Config.customColorsOn) { 'Custom' } else { $script:Config.theme } }

function Sync-ThemeButtons {
    $active = Get-ActiveTheme
    foreach ($button in @($script:ThemeUI.DarkThemes.Children) + @($script:ThemeUI.LightThemes.Children) + $script:ThemeUI.Custom) {
        $isActive = $button.Tag -eq $active
        $button.Content = if ($isActive) { "✓ $($button.Tag)" } else { $button.Tag }
        $button.FontWeight = if ($isActive) { 'Bold' } else { 'Normal' }
    }
    $script:ThemeUI.CustomPanel.Visibility = if ($active -eq 'Custom') { 'Visible' } else { 'Collapsed' }
}

# The smallest part under the pointer. Works for disabled buttons too.
function Find-PartAt {
    param([System.Windows.Point]$Point)
    $found = $null
    foreach ($name in $script:Parts.Keys) {
        $element = $script:Window.FindName($name)
        if (-not $element.IsVisible -or $element.ActualWidth -le 0) { continue }
        $area = $element.TransformToAncestor($script:Window).TransformBounds((New-Object System.Windows.Rect(0, 0, $element.ActualWidth, $element.ActualHeight)))
        if ($area.Contains($Point) -and (-not $found -or $area.Width * $area.Height -lt $found.Area.Width * $found.Area.Height)) {
            $found = [pscustomobject]@{ Name = $name; Area = $area }
        }
    }
    return $found
}

function Set-PickMode {
    param([bool]$On)
    $script:PickMode = $On
    $script:PickOutline.Visibility = 'Collapsed'
    [System.Windows.Input.Mouse]::OverrideCursor = if ($On) { [System.Windows.Input.Cursors]::Cross } else { $null }
    if ($script:ThemeUI) { $script:ThemeUI.Pick.Content = if ($On) { 'Now click any part of Master Prompter (Esc cancels)' } else { 'Click a part of the window' } }
}

function Open-ThemeWindow {
    if ($script:ThemeUI) { $script:ThemeUI.Window.Activate() | Out-Null; return }
    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Theme and Colors" Width="430" SizeToContent="Height" ResizeMode="NoResize" ShowInTaskbar="False"
        Background="#16171B" Foreground="#ECEEF2" Topmost="True" FontFamily="Segoe UI">
    <Window.Resources>
$($script:SharedDarkStyles)
        <Style TargetType="RadioButton">
            <Setter Property="Foreground" Value="#ECEEF2"/>
            <Setter Property="Margin" Value="0,0,16,0"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Style.Triggers><Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger></Style.Triggers>
        </Style>
    </Window.Resources>
    <StackPanel Margin="18,12,18,16">
        <TextBlock Text="Dark themes" FontSize="14" FontWeight="SemiBold" Foreground="#FFFFFF" Margin="0,0,0,6"/>
        <UniformGrid x:Name="DarkThemes" Columns="4"/>
        <TextBlock Text="Light themes" FontSize="14" FontWeight="SemiBold" Foreground="#FFFFFF" Margin="0,6,0,6"/>
        <UniformGrid x:Name="LightThemes" Columns="4"/>
        <TextBlock Text="Your own colors" FontSize="14" FontWeight="SemiBold" Foreground="#FFFFFF" Margin="0,6,0,2"/>
        <TextBlock Text="Starts from the theme above. Choose Custom to change single parts." Foreground="#8E939E" FontSize="12" Margin="0,0,0,6"/>
        <Button x:Name="Custom" Tag="Custom" Style="{StaticResource GhostBtn}" HorizontalAlignment="Left" MinWidth="96"/>
        <StackPanel x:Name="CustomPanel">
        <TextBlock Text="1. What do you want to color?" FontWeight="SemiBold" Margin="0,14,0,6"/>
        <Button x:Name="Pick" Style="{StaticResource PrimaryBtn}"/>
        <ComboBox x:Name="PartList" Style="{StaticResource DarkCombo}" Margin="0,6,0,0" AutomationProperties.Name="Part to color" ToolTip="Or choose the part from this list"/>
        <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
            <RadioButton x:Name="Background" Content="Background"/>
            <RadioButton x:Name="Text" Content="Text"/>
            <RadioButton x:Name="Border" Content="Border"/>
        </StackPanel>
        <TextBlock Text="2. Pick a color. It is saved right away." FontWeight="SemiBold" Margin="0,14,0,8"/>
        <Grid>
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <StackPanel>
                <Canvas x:Name="Wheel" Width="180" Height="180" Background="Transparent" Cursor="Cross">
                    <Image x:Name="WheelImage" Width="180" Height="180"/>
                    <Ellipse x:Name="Marker" Width="14" Height="14" Stroke="#FFFFFF" StrokeThickness="2.5" IsHitTestVisible="False">
                        <Ellipse.Effect><DropShadowEffect BlurRadius="3" ShadowDepth="0" Opacity="1"/></Ellipse.Effect>
                    </Ellipse>
                </Canvas>
                <TextBlock Text="Brightness" Style="{StaticResource Label}"/>
                <Slider x:Name="Bright" Minimum="0" Maximum="100" LargeChange="10" SmallChange="1" AutomationProperties.Name="Brightness"/>
            </StackPanel>
            <StackPanel Grid.Column="1" Margin="18,0,0,0">
                <Border x:Name="Swatch" Height="34" CornerRadius="8" BorderBrush="#4A4E59" BorderThickness="1"/>
                <TextBlock Text="Hex or RGB code" Style="{StaticResource Label}"/>
                <TextBox x:Name="Hex" Style="{StaticResource Input}" AutomationProperties.Name="Hex or RGB code"/>
                <TextBlock Text="Red, green, blue (0 to 255)" Style="{StaticResource Label}"/>
                <UniformGrid Columns="3">
                    <TextBox x:Name="Red" Style="{StaticResource Input}" Margin="0,0,5,0" AutomationProperties.Name="Red"/>
                    <TextBox x:Name="Green" Style="{StaticResource Input}" Margin="0,0,5,0" AutomationProperties.Name="Green"/>
                    <TextBox x:Name="Blue" Style="{StaticResource Input}" AutomationProperties.Name="Blue"/>
                </UniformGrid>
                <Button x:Name="ResetPart" Content="Undo this color" Style="{StaticResource GhostBtn}" Margin="0,14,0,0"/>
                <Button x:Name="ResetAll" Content="Remove all my colors" Style="{StaticResource GhostBtn}" Margin="0,6,0,0"/>
            </StackPanel>
        </Grid>
        </StackPanel>
    </StackPanel>
</Window>
"@
    $sw = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader($xaml)))
    $sw.Owner = $script:Window
    if ($script:WpfAppIcon) { $sw.Icon = $script:WpfAppIcon }
    $ui = @{ Window = $sw; Part = ''; Kind = ''; Hue = 0.0; Sat = 0.0; Updating = $false }
    foreach ($name in 'DarkThemes', 'LightThemes', 'Custom', 'CustomPanel', 'Pick', 'PartList', 'Background', 'Text', 'Border', 'Wheel', 'WheelImage', 'Marker', 'Bright', 'Swatch', 'Hex', 'Red', 'Green', 'Blue', 'ResetPart', 'ResetAll') {
        $ui[$name] = $sw.FindName($name)
    }
    $script:ThemeUI = $ui
    $ui.WheelImage.Source = [System.Windows.Media.Imaging.BitmapSource]::Create(
        360, 360, 192, 192, [System.Windows.Media.PixelFormats]::Bgra32, $null, [MasterPrompterNative.Win32]::ColorWheel(360), 1440)

    foreach ($name in $script:Themes.Keys) {
        $colors = $script:Themes[$name]
        $button = New-Object System.Windows.Controls.Button
        $button.Tag = $name
        $button.Style = $sw.FindResource('GhostBtn')
        $button.Margin = New-Object System.Windows.Thickness(0, 0, 6, 6)
        $button.Padding = New-Object System.Windows.Thickness(2, 7, 2, 7)
        $button.Background = New-Brush $colors[0]; $button.Foreground = New-Brush $colors[4]; $button.BorderBrush = New-Brush $colors[7]
        $button.Add_Click({ param($s, $e); Use-Theme $s.Tag })
        $list = if (Test-LightTheme $name) { $ui.LightThemes } else { $ui.DarkThemes }
        $list.Children.Add($button) | Out-Null
    }
    $ui.Custom.Add_Click({ Use-Theme 'Custom' })
    foreach ($part in $script:Parts.Values) { $ui.PartList.Items.Add($part.Label) | Out-Null }

    $ui.Pick.Add_Click({ Set-PickMode (-not $script:PickMode) })
    $ui.PartList.Add_SelectionChanged({
        if ($script:ThemeUI.Updating) { return }
        Select-Part @($script:Parts.Keys)[$script:ThemeUI.PartList.SelectedIndex] $script:ThemeUI.Kind
    })
    foreach ($kind in $script:PartProperties.Keys) {
        $ui[$kind].Add_Checked({
            param($s, $e)
            if (-not $script:ThemeUI.Updating) { Select-Part $script:ThemeUI.Part $s.Name }
        })
    }

    $fromWheel = {
        param($s, $e)
        $ui = $script:ThemeUI
        if ($e.LeftButton -ne 'Pressed') { return }
        $ui.Wheel.CaptureMouse() | Out-Null
        $point = $e.GetPosition($ui.Wheel)
        $ui.Hue = ([math]::Atan2($point.Y - 90, $point.X - 90) * 180 / [math]::PI + 360) % 360
        $ui.Sat = [math]::Min(1, [math]::Sqrt([math]::Pow($point.X - 90, 2) + [math]::Pow($point.Y - 90, 2)) / 90)
        # Black stays black wherever you click, so give it some light
        $value = if ($ui.Bright.Value -lt 5) { 1 } else { $ui.Bright.Value / 100 }
        $rgb = [MasterPrompterNative.Win32]::HsvToRgb($ui.Hue, $ui.Sat, $value)
        Use-PickerColor ([System.Windows.Media.Color]::FromRgb($rgb[0], $rgb[1], $rgb[2]))
    }
    $ui.Wheel.Add_MouseLeftButtonDown($fromWheel)
    $ui.Wheel.Add_MouseMove($fromWheel)
    $ui.Wheel.Add_MouseLeftButtonUp({ $script:ThemeUI.Wheel.ReleaseMouseCapture(); Save-Config })
    $ui.Bright.Add_ValueChanged({
        $ui = $script:ThemeUI
        if ($ui.Updating) { return }
        $rgb = [MasterPrompterNative.Win32]::HsvToRgb($ui.Hue, $ui.Sat, $ui.Bright.Value / 100)
        Use-PickerColor ([System.Windows.Media.Color]::FromRgb($rgb[0], $rgb[1], $rgb[2]))
    })
    $ui.Bright.Add_LostMouseCapture({ Save-Config })

    $fromFields = {
        param($s, $e)
        $ui = $script:ThemeUI
        if ($ui.Updating) { return }
        $code = if ($s -eq $ui.Hex) { $ui.Hex.Text } else { "$($ui.Red.Text), $($ui.Green.Text), $($ui.Blue.Text)" }
        $color = ConvertTo-Color $code
        $s.BorderBrush = New-Brush $(if ($color) { '#32353D' } else { '#F87171' })
        if ($color) { Use-PickerColor $color $s; Save-Config }
    }
    foreach ($field in $ui.Hex, $ui.Red, $ui.Green, $ui.Blue) { $field.Add_TextChanged($fromFields) }

    $ui.ResetPart.Add_Click({
        $ui = $script:ThemeUI
        $script:Config.customColors.Remove("$($ui.Part).$($ui.Kind)")
        Update-Part $ui.Part $ui.Kind
        Save-Config
        Select-Part $ui.Part $ui.Kind
    })
    $ui.ResetAll.Add_Click({
        if (-not (Confirm-Loss $script:ThemeUI.Window 'Remove all your own colors?')) { return }
        $script:Config.customColors.Clear()
        $script:Config.customColorsOn = $false
        Update-Theme
        Save-Config
        Sync-ThemeButtons
        Select-Part $script:ThemeUI.Part $script:ThemeUI.Kind
    })
    $sw.Add_PreviewKeyDown({ param($s, $e); if ($e.Key -eq 'Escape' -and $script:PickMode) { Set-PickMode $false; $e.Handled = $true } })
    $sw.Add_Closed({ Set-PickMode $false; Save-Config; $script:ThemeUI = $null })

    Set-PickMode $false
    Sync-ThemeButtons
    Select-Part 'EnhanceBtn'

    # Beside the main window, so its parts can be clicked
    $area = Get-ScreenArea
    $right = $script:Window.Left + $script:Window.ActualWidth
    $sw.WindowStartupLocation = 'Manual'
    $sw.Left = if ($right + 430 -le $area.Right) { $right } else { [math]::Max($area.Left, $script:Window.Left - 430) }
    $sw.Top = [math]::Max($area.Top, [math]::Min($script:Window.Top, $area.Bottom - 720))
    $sw.Show()
}

function Use-Theme {
    param([string]$Name)
    $script:Config.customColorsOn = ($Name -eq 'Custom')
    if ($Name -ne 'Custom') { $script:Config.theme = $Name }
    Update-Theme
    Save-Config
    if ($script:ThemeUI) {
        Set-PickMode $false
        Sync-ThemeButtons
        Select-Part $script:ThemeUI.Part $script:ThemeUI.Kind
    }
}

function New-Menu {
    # A menu opens outside the window, so it needs the window's theme and styles passed to it
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Resources.MergedDictionaries.Add($script:Window.Resources)
    return $menu
}

function Add-MenuItem {
    param($Menu, [string]$Text, [scriptblock]$Action, [bool]$Checked = $false)
    $item = New-Object System.Windows.Controls.MenuItem
    $item.Header = $Text
    $item.IsChecked = $Checked
    if ($Action) { $item.Add_Click($Action) }
    $Menu.Items.Add($item) | Out-Null
    return $item
}

function Open-SettingsMenu {
    $menu = New-Menu
    Add-MenuItem $menu 'Models and API keys...' { Open-ManageModelsModal } | Out-Null
    Add-MenuItem $menu 'Categories...' { Open-ManageCategoriesModal } | Out-Null
    $menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    $themes = Add-MenuItem $menu 'Theme'
    foreach ($name in @($script:Themes.Keys) + 'Custom') {
        Add-MenuItem $themes $name { param($s, $e); Use-Theme ([string]$s.Header); if ($s.Header -eq 'Custom') { Open-ThemeWindow } } ($name -eq (Get-ActiveTheme)) | Out-Null
    }
    Add-MenuItem $menu 'Theme and colors...' { Open-ThemeWindow } | Out-Null
    $menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    Add-MenuItem $menu 'Keep on top of other windows' { Switch-Pin } ([bool]$script:Config.pinned) | Out-Null
    Add-MenuItem $menu 'Show suggestions (Assist)' { Switch-Assist } $script:AssistVisible | Out-Null
    Add-MenuItem $menu 'Snow' { Switch-Snow } $script:SnowEnabled | Out-Null
    $menu.PlacementTarget = $script:ManageModelsBtn
    $menu.Placement = 'Bottom'
    $menu.IsOpen = $true
    $script:SettingsMenu = $menu
}

function Show-PinHelp {
    [System.Windows.MessageBox]::Show($script:Window,
        "Windows did not pin it for you. You can do it yourself:`n`nRight-click the Master Prompter icon on the taskbar and choose 'Pin to taskbar'.",
        'Master Prompter', 'OK', 'Information') | Out-Null
}

# Windows only lets an app ask. It shows its own question, and needs a Start menu entry first.
function Request-TaskbarPin {
    try {
        $exe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Programs')) 'Master Prompter.lnk'))
        $shortcut.TargetPath = $exe
        $shortcut.WorkingDirectory = $script:AppDir
        $shortcut.Save()

        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $manager = [Windows.UI.Shell.TaskbarManager, Windows.UI.Shell, ContentType = WindowsRuntime]::GetDefault()
        if (-not $manager.IsPinningAllowed) { throw 'Pinning is not allowed here.' }
        $asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        } | Select-Object -First 1
        $script:PinTask = $asTask.MakeGenericMethod([bool]).Invoke($null, @($manager.RequestPinCurrentAppAsync()))
    } catch { Show-PinHelp; return }

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(300)
    $timer.Add_Tick({
        param($s, $e)
        if (-not $script:PinTask.IsCompleted) { return }
        $s.Stop()
        if ($script:PinTask.Status -eq 'RanToCompletion' -and $script:PinTask.Result) { Set-Status -Text 'Pinned to the taskbar' -Tone 'ok' -ResetAfterMs 2800 }
        else { Show-PinHelp }
    })
    $timer.Start()
}

function Show-TaskbarQuestion {
    # Run from source, the taskbar icon belongs to PowerShell, so pinning it would pin the wrong program
    $isExe = [System.Diagnostics.Process]::GetCurrentProcess().ProcessName -notmatch '^(powershell|pwsh)'
    if ($script:Config.taskbarAsked -or -not $isExe) { return }
    $script:Config.taskbarAsked = $true
    Save-Config
    $answer = [System.Windows.MessageBox]::Show($script:Window, 'Do you want to pin Master Prompter to your taskbar?', 'Master Prompter', 'YesNo', 'Question')
    if ($answer -eq 'Yes') { Request-TaskbarPin }
}

# -------- MODAL 4: Models and API keys --------
function Open-ManageModelsModal {
    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Models and API Keys" Width="490" Height="420"
        WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        Background="#16171B" Foreground="#ECEEF2" Topmost="True" FontFamily="Segoe UI">
    <Window.Resources>
$($script:SharedDarkStyles)
    </Window.Resources>
    <Grid Margin="20,16,20,16">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <StackPanel Grid.Row="0" Margin="0,0,0,10">
            <TextBlock Text="Models and API keys" FontSize="17" FontWeight="SemiBold" Foreground="#FFFFFF"/>
            <TextBlock Text="● marks the model in use. Select one to edit or remove it." Foreground="#8E939E" FontSize="12" Margin="0,2,0,0"/>
        </StackPanel>
        <ListBox x:Name="ModelList" Grid.Row="1" Background="#1D1F25" Foreground="#ECEEF2" BorderBrush="#32353D" BorderThickness="1" Padding="4"/>
        <StackPanel Grid.Row="2" Orientation="Horizontal" Margin="0,12,0,0" HorizontalAlignment="Right">
            <Button x:Name="OpenFolderBtn" Content="Open app folder" Style="{StaticResource GhostBtn}" Margin="0,0,8,0"/>
            <Button x:Name="DeleteBtn" Content="Remove" Style="{StaticResource DangerBtn}" Margin="0,0,8,0"/>
            <Button x:Name="EditBtn" Content="Edit" Style="{StaticResource GhostBtn}" Margin="0,0,8,0"/>
            <Button x:Name="AddBtn" Content="+ Add model" Style="{StaticResource PrimaryBtn}"/>
        </StackPanel>
    </Grid>
</Window>
"@
    $sw = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader($xaml)))
    $sw.Owner = $script:Window
    if ($script:WpfAppIcon) { $sw.Icon = $script:WpfAppIcon }
    $script:ManageModelsUI = @{
        Window        = $sw
        ModelList     = $sw.FindName('ModelList')
        OpenFolderBtn = $sw.FindName('OpenFolderBtn')
        DeleteBtn     = $sw.FindName('DeleteBtn')
        EditBtn       = $sw.FindName('EditBtn')
        AddBtn        = $sw.FindName('AddBtn')
    }
    function Refresh-ModelList {
        $ui = $script:ManageModelsUI
        $ui.ModelList.Items.Clear()
        foreach ($m in @($script:Config.models)) {
            $li = New-Object System.Windows.Controls.ListBoxItem
            $activeMark = if ($m.id -eq $script:Config.activeModelId) { '● ' } else { '   ' }
            $li.Content = "$activeMark$($m.displayName)"
            $li.Tag = [string]$m.id
            $li.Padding = New-Object System.Windows.Thickness(8, 6, 8, 6)
            $ui.ModelList.Items.Add($li) | Out-Null
        }
        if ($ui.ModelList.Items.Count -gt 0) { $ui.ModelList.SelectedIndex = 0 }
    }
    Refresh-ModelList

    $script:ManageModelsUI.OpenFolderBtn.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$script:AppDir`"" | Out-Null })
    $script:ManageModelsUI.AddBtn.Add_Click({
        Open-ModelModal | Out-Null
        Refresh-ModelList
    })
    $script:ManageModelsUI.EditBtn.Add_Click({
        $sel = $script:ManageModelsUI.ModelList.SelectedItem
        if (-not $sel) { return }
        Open-ModelModal -EditModelId ([string]$sel.Tag) | Out-Null
        Refresh-ModelList
    })
    $script:ManageModelsUI.DeleteBtn.Add_Click({
        $sel = $script:ManageModelsUI.ModelList.SelectedItem
        if (-not $sel) { return }
        $mid = [string]$sel.Tag
        if (-not (Confirm-Loss $script:ManageModelsUI.Window 'Remove this model and its saved API key?')) { return }
        $script:Config.models = @(@($script:Config.models) | Where-Object { $_.id -ne $mid })
        if ($script:Config.activeModelId -eq $mid) {
            $script:Config.activeModelId = if (@($script:Config.models).Count -gt 0) { $script:Config.models[0].id } else { $null }
        }
        Save-Config
        Populate-ModelCombo
        Refresh-ModelList
    })

    $sw.ShowDialog() | Out-Null
    $script:ManageModelsUI = $null
}

# -------- Core Actions --------
function Dispose-CurrentJob {
    if ($script:CurrentJob) { try { $script:CurrentJob.Ps.Dispose() } catch { }; $script:CurrentJob = $null }
    if ($script:CurrentRunspace) { try { $script:CurrentRunspace.Dispose() } catch { }; $script:CurrentRunspace = $null }
}

function Start-Enhance {
    param([ValidateSet('enhance', 'rephrase', 'external-enhance', 'external-rephrase')][string]$Mode = 'enhance')
    if ($script:IsBusy) { return }

    $active = Get-ActiveModel
    if (-not $active) {
        Open-ModelModal -IsFirstLaunch | Out-Null
        return
    }

    $draft = $script:PromptBox.Text
    if ([string]::IsNullOrWhiteSpace($draft)) {
        Set-Status -Text 'Type a prompt first' -Tone 'warn' -ResetAfterMs 1800
        $script:PromptBox.Focus() | Out-Null
        return
    }

    $meta = $script:Providers[$active.provider]
    $apiKey = ''
    if ($meta.NeedsKey) {
        $dec = Unprotect-ApiKey ([string]$active.apiKeyEncrypted)
        if (-not $dec.Ok -or -not $dec.Key) {
            Set-Status -Text 'Key unreadable — please re-enter it' -Tone 'warn' -ResetAfterMs 2800
            Open-ModelModal -EditModelId ([string]$active.id) | Out-Null
            return
        }
        $apiKey = $dec.Key
    }

    $script:EnhanceMode = $Mode
    $script:EnhanceCaretIndex = $script:PromptBox.CaretIndex
    $script:EnhanceSelectionStart = $script:PromptBox.SelectionStart
    $script:EnhanceSelectionLength = $script:PromptBox.SelectionLength
    if ($Mode -like '*rephrase') {
        $sourceApp = if ($Mode -eq 'external-rephrase') { $script:ExternalSourceApp } else { '' }
        $sysPrompt = Build-RephraseSystemPrompt -SourceApp $sourceApp
    } else {
        $cat = Get-ActiveCategory
        $sysPrompt = Build-SystemPrompt $cat
    }

    # Use-ExternalText already pushed the draft it replaced
    if ($Mode -notlike 'external-*') { $script:UndoStack.Push($draft) }
    $script:RedoStack.Clear()
    $script:UndoBtn.IsEnabled = $true
    $script:RedoBtn.IsEnabled = $false
    $script:IsBusy = $true
    $script:ModelCombo.IsEnabled = $false
    $script:PromptBox.IsReadOnly = $true
    Sync-ActionButtonUI
    $operationText = switch ($Mode) {
        'rephrase' { 'Rephrasing' }
        'external-rephrase' { "Rephrasing text from $script:ExternalSourceApp" }
        'external-enhance' { "Rewriting text from $script:ExternalSourceApp" }
        default { 'Analyzing & rewriting' }
    }
    Set-Status -Text "$operationText ($($active.displayName))..." -Tone 'working'

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    $ps.AddScript($script:CallAiScript).
        AddArgument([string]$active.provider).
        AddArgument([string]$apiKey).
        AddArgument([string]$active.modelName).
        AddArgument([string]$active.baseUrl).
        AddArgument([double]$active.settings.temperature).
        AddArgument([int]$active.settings.maxOutputTokens).
        AddArgument([string]$sysPrompt).
        AddArgument([string]$draft) | Out-Null
    if ($Mode -like '*rephrase') {
        $ps.AddArgument('Rephrase the text below. Output ONLY the rephrased text, never your analysis or notes about it.') | Out-Null
    }

    $handle = $ps.BeginInvoke()
    $script:CurrentRunspace = $rs
    $script:CurrentJob = [pscustomobject]@{ Ps = $ps; Handle = $handle }
}

function Clear-AllPromptText {
    if ($script:IsBusy -or [string]::IsNullOrEmpty($script:PromptBox.Text)) { return }
    $script:UndoStack.Push($script:PromptBox.Text)
    $script:RedoStack.Clear()
    $script:UndoBtn.IsEnabled = $true
    $script:RedoBtn.IsEnabled = $false
    $script:PromptBox.Clear()
    Save-DraftText
    if ($script:AssistVisible) { Update-SuggestionPanel }
    Set-Status -Text 'Draft text cleared — Undo restores it' -Tone 'ok' -ResetAfterMs 1800
    $script:PromptBox.Focus() | Out-Null
}

function Undo-LastEnhance {
    if ($script:IsBusy -or $script:UndoStack.Count -eq 0) { return }
    $script:RedoStack.Push([string]$script:PromptBox.Text)
    $prev = $script:UndoStack.Pop()
    $script:PromptBox.Text = $prev
    $script:PromptBox.CaretIndex = $prev.Length
    $script:UndoBtn.IsEnabled = ($script:UndoStack.Count -gt 0)
    $script:RedoBtn.IsEnabled = $true
    $script:PromptBox.Focus() | Out-Null
    Set-Status -Text 'Original draft restored' -Tone 'ok' -ResetAfterMs 1600
}

function Redo-LastChange {
    if ($script:IsBusy -or $script:RedoStack.Count -eq 0) { return }
    $script:UndoStack.Push([string]$script:PromptBox.Text)
    $next = $script:RedoStack.Pop()
    $script:PromptBox.Text = $next
    $script:PromptBox.CaretIndex = $next.Length
    $script:UndoBtn.IsEnabled = ($script:UndoStack.Count -gt 0)
    $script:RedoBtn.IsEnabled = ($script:RedoStack.Count -gt 0)
    $script:PromptBox.Focus() | Out-Null
    Set-Status -Text 'Draft change restored' -Tone 'ok' -ResetAfterMs 1600
}

function Get-SourceApp {
    $hwnd = [MasterPrompterNative.Win32]::FindSourceWindow([uint32]$PID)
    if ($hwnd -eq [IntPtr]::Zero) { return $null }
    [uint32]$sourcePid = 0
    [MasterPrompterNative.Win32]::GetWindowThreadProcessId($hwnd, [ref]$sourcePid) | Out-Null
    $name = ''
    try {
        $process = Get-Process -Id $sourcePid
        # Store apps share one host process, so their window title is the useful name
        if ($process.ProcessName -eq 'ApplicationFrameHost') { $name = [MasterPrompterNative.Win32]::WindowTitle($hwnd) }
        elseif ($process.Description) { $name = $process.Description }
        else { $name = $process.ProcessName }
    } catch { }
    if (-not $name) { $name = 'the other app' }
    return [pscustomobject]@{ Hwnd = $hwnd; Name = $name }
}

function Enter-App {
    param([IntPtr]$Hwnd)
    [MasterPrompterNative.Win32]::SetForegroundWindow($Hwnd) | Out-Null
    for ($i = 0; $i -lt 20 -and [MasterPrompterNative.Win32]::GetForegroundWindow() -ne $Hwnd; $i++) { Start-Sleep -Milliseconds 25 }
    if ([MasterPrompterNative.Win32]::GetForegroundWindow() -ne $Hwnd) { return $false }
    Start-Sleep -Milliseconds 120
    return $true
}

# Returns $null when the clipboard holds something that cannot be put back
function Get-ClipboardBackup {
    try {
        $backup = New-Object System.Windows.Forms.DataObject
        $old = [System.Windows.Forms.Clipboard]::GetDataObject()
        $formats = @(if ($old) { $old.GetFormats($false) })
        foreach ($format in $formats) {
            try { $data = $old.GetData($format, $false); if ($null -ne $data) { $backup.SetData($format, $false, $data) } } catch { }
        }
        $saved = @($backup.GetFormats($false)).Count
        if ($formats.Count -gt 0 -and $saved -eq 0) { return $null }
        return [pscustomobject]@{ Data = $backup; IsEmpty = ($saved -eq 0) }
    } catch { return $null }
}

function Restore-Clipboard {
    param($Backup)
    try {
        if ($Backup.IsEmpty) { [System.Windows.Forms.Clipboard]::Clear() } else { [System.Windows.Forms.Clipboard]::SetDataObject($Backup.Data, $true, 5, 50) }
    } catch { }
}

# Copies through the clipboard for apps that do not expose their text, then puts the old contents back
function Copy-SelectionFromApp {
    $backup = Get-ClipboardBackup
    if (-not $backup) { return '' }
    $before = [MasterPrompterNative.Win32]::GetClipboardSequenceNumber()
    # Ctrl+Insert, because Ctrl+C would stop a running command in a terminal
    [System.Windows.Forms.SendKeys]::SendWait('^{INSERT}')
    for ($i = 0; $i -lt 20 -and [MasterPrompterNative.Win32]::GetClipboardSequenceNumber() -eq $before; $i++) { Start-Sleep -Milliseconds 25 }
    if ([MasterPrompterNative.Win32]::GetClipboardSequenceNumber() -eq $before) { return '' }
    Start-Sleep -Milliseconds 50
    try { return [System.Windows.Forms.Clipboard]::GetText() } catch { return '' } finally { Restore-Clipboard $backup }
}

# Apps report line breaks and embedded objects differently
function Format-AppText {
    param([string]$Text)
    return ($Text -replace [string][char]0xFFFC, '' -replace "`r`n|`r|`n", "`r`n")
}

function Test-SameText {
    param([string]$A, [string]$B)
    return (($A -replace '\s', '') -ceq ($B -replace '\s', ''))
}

function Read-TextBox {
    param([System.Windows.Automation.AutomationElement]$Element)
    $limit = 20001
    $textPattern = $null; $valuePattern = $null
    $hasText = $Element.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$textPattern)
    $hasValue = $Element.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$valuePattern)
    # A read-only element, such as a web page, is not a text box
    $editable = if ($hasValue) { -not $valuePattern.Current.IsReadOnly } else { $hasText }
    $ranges = @(if ($hasText) { $textPattern.GetSelection() })
    $all = if (-not $editable) { '' } elseif ($hasText) { $textPattern.DocumentRange.GetText($limit) } else { $valuePattern.Current.Value }
    # Chrome reports the label or placeholder of an empty box as its text, but leaves the value blank
    if ($hasValue -and $Element.Current.FrameworkId -eq 'Chrome' -and [string]::IsNullOrWhiteSpace($valuePattern.Current.Value)) { $all = '' }
    return [pscustomobject]@{
        Editable    = $editable
        TextPattern = if ($hasText) { $textPattern } else { $null }
        Ranges      = $ranges
        Selected    = Format-AppText ((@($ranges | ForEach-Object { $_.GetText($limit) })) -join "`r`n")
        All         = Format-AppText $all
    }
}

function Find-TextBoxes {
    param([IntPtr]$Hwnd)
    $ae = [System.Windows.Automation.AutomationElement]
    $is = { param($property, $value) New-Object System.Windows.Automation.PropertyCondition($property, $value) }
    $types = New-Object System.Windows.Automation.OrCondition(
        (& $is $ae::ControlTypeProperty ([System.Windows.Automation.ControlType]::Edit)),
        (& $is $ae::ControlTypeProperty ([System.Windows.Automation.ControlType]::Document)))
    $condition = New-Object System.Windows.Automation.AndCondition(
        $types, (& $is $ae::IsPasswordProperty $false), (& $is $ae::IsOffscreenProperty $false), (& $is $ae::IsEnabledProperty $true))
    foreach ($element in $ae::FromHandle($Hwnd).FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)) {
        try {
            # Browser address bars, and the edit part of drop-downs such as Word's font list
            if ($element.Current.ClassName -eq 'OmniboxViewViews' -or $element.Current.AutomationId -eq 'urlbar-input') { continue }
            $parent = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($element)
            if ($parent -and $parent.Current.ControlType -eq [System.Windows.Automation.ControlType]::ComboBox) { continue }
            $box = Read-TextBox $element
            if ($box.Editable -and -not [string]::IsNullOrWhiteSpace($box.All)) {
                [pscustomobject]@{ Text = $box.All; Element = $element; Whole = $true; Ranges = @(); CanReplace = $true }
            }
        } catch { }
    }
}

# Looks in the foreground app for selected text, then for text boxes with text in them
function Read-ForegroundText {
    param([IntPtr]$Hwnd)
    $class = [MasterPrompterNative.Win32]::WindowClass($Hwnd)
    $isTerminal = $class -match '^(ConsoleWindowClass|CASCADIA_HOSTING_WINDOW_CLASS|mintty|PuTTY|VirtualConsoleClass)$'
    # Browsers and apps built on them only start describing their content once asked
    $attempts = if ($class -match '^(Chrome_WidgetWin|Mozilla)') { 10 } else { 1 }
    for ($i = 0; $i -lt $attempts; $i++) {
        if ($i -gt 0) { Start-Sleep -Milliseconds 200 }
        try {
            $element = [System.Windows.Automation.AutomationElement]::FocusedElement
            if ($element) {
                if ($element.Current.IsPassword) { return }
                $box = Read-TextBox $element
                if (-not [string]::IsNullOrWhiteSpace($box.Selected)) {
                    return [pscustomobject]@{ Text = $box.Selected; Element = $element; Whole = $false; Ranges = $box.Ranges; CanReplace = ($box.Editable -and -not $isTerminal) }
                }
            }
        } catch { }
        if ($isTerminal) { return }
        try { $boxes = @(Find-TextBoxes $Hwnd) } catch { $boxes = @() }
        if ($boxes.Count -gt 0) { return $boxes }
    }
    $copied = Copy-SelectionFromApp
    if (-not [string]::IsNullOrWhiteSpace($copied)) {
        return [pscustomobject]@{ Text = $copied; Element = $null; Whole = $false; Ranges = @(); CanReplace = $true }
    }
}

function Use-ExternalText {
    param($Box, $Source, [string]$Mode)
    if ($script:IsBusy) { return }
    if ($Box.Text.Length -gt 20000) {
        Set-Status -Text 'Too much text: select 20,000 letters or less' -Tone 'warn' -ResetAfterMs 5000
        return
    }
    $script:UndoStack.Push([string]$script:PromptBox.Text)
    $script:RedoStack.Clear()
    $script:PromptBox.Text = $Box.Text.TrimEnd()
    $script:PromptBox.CaretIndex = $script:PromptBox.Text.Length
    $script:ExternalTarget = if ($Box.CanReplace) {
        [pscustomobject]@{ Hwnd = $Source.Hwnd; Name = $Source.Name; Element = $Box.Element; Whole = $Box.Whole; Ranges = $Box.Ranges; Text = $Box.Text }
    } else { $null }
    Sync-ActionButtonUI
    $script:ExternalSourceApp = $Source.Name
    Start-Enhance -Mode $Mode
    $script:ExternalSourceApp = ''
}

function Show-TextBoxMenu {
    param($Boxes, $Source, [string]$Mode, $Button)
    $menu = New-Menu
    $title = New-Object System.Windows.Controls.MenuItem
    $title.Header = "Which text in $($Source.Name)?"
    $title.IsEnabled = $false
    $menu.Items.Add($title) | Out-Null
    $script:ExternalChoice = [pscustomobject]@{ Boxes = $Boxes; Source = $Source; Mode = $Mode; Menu = $menu }
    for ($i = 0; $i -lt $Boxes.Count; $i++) {
        $preview = ($Boxes[$i].Text -replace '\s+', ' ').Trim()
        if ($preview.Length -gt 70) { $preview = $preview.Substring(0, 69) + '…' }
        $label = New-Object System.Windows.Controls.TextBlock
        $label.Text = $preview
        $item = New-Object System.Windows.Controls.MenuItem
        $item.Header = $label
        $item.Tag = $i
        [System.Windows.Automation.AutomationProperties]::SetName($item, $preview)
        $item.Add_Click({
            param($s, $e)
            $choice = $script:ExternalChoice
            Use-ExternalText -Box $choice.Boxes[[int]$s.Tag] -Source $choice.Source -Mode $choice.Mode
        })
        $menu.Items.Add($item) | Out-Null
    }
    $menu.PlacementTarget = $Button
    $menu.Placement = 'Top'
    $menu.IsOpen = $true
}

function Start-ExternalAction {
    param([string]$Mode, $Button)
    if ($script:IsBusy) { return }
    if (-not (Get-ActiveModel)) { Open-ModelModal -IsFirstLaunch | Out-Null; return }

    $source = Get-SourceApp
    if (-not $source) {
        Set-Status -Text 'No other app window is open' -Tone 'warn' -ResetAfterMs 3000
        return
    }

    $boxes = @()
    try {
        if (Enter-App $source.Hwnd) { $boxes = @(Read-ForegroundText $source.Hwnd) }
    } finally {
        $script:Window.Activate() | Out-Null
    }

    if ($boxes.Count -eq 0) {
        Set-Status -Text "Select some text first in $($source.Name)" -Tone 'warn' -ResetAfterMs 5000
    } elseif ($boxes.Count -eq 1) {
        Use-ExternalText -Box $boxes[0] -Source $source -Mode $Mode
    } else {
        Show-TextBoxMenu -Boxes $boxes -Source $source -Mode $Mode -Button $Button
    }
}

# Selects the original text again. Returns $false when it is no longer there, so nothing else gets overwritten.
function Select-ExternalTarget {
    param($Target)
    if (-not $Target.Element) { return (Test-SameText (Copy-SelectionFromApp) $Target.Text) }
    $Target.Element.SetFocus()
    Start-Sleep -Milliseconds 100
    if (-not $Target.Element.Current.HasKeyboardFocus) { return $false }
    $box = Read-TextBox $Target.Element

    if (-not $Target.Whole) {
        if (Test-SameText $box.Selected $Target.Text) { return $true }
        try { $Target.Ranges[0].Select() } catch { return $false }
        Start-Sleep -Milliseconds 100
        return (Test-SameText (Read-TextBox $Target.Element).Selected $Target.Text)
    }

    # An empty box, for example after sending a chat message, has nothing to lose
    if ([string]::IsNullOrWhiteSpace($box.All)) { return $true }
    if (-not (Test-SameText $box.All $Target.Text)) { return $false }
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    Start-Sleep -Milliseconds 100
    if (-not $box.TextPattern) { return $true }
    if (Test-SameText (Read-TextBox $Target.Element).Selected $Target.Text) { return $true }
    # Some boxes ignore Ctrl+A
    try { $box.TextPattern.DocumentRange.Select() } catch { return $false }
    Start-Sleep -Milliseconds 100
    return (Test-SameText (Read-TextBox $Target.Element).Selected $Target.Text)
}

function Send-TextToApp {
    $target = $script:ExternalTarget
    if ($script:IsBusy -or -not $target) { return }
    $text = [string]$script:PromptBox.Text
    if ([string]::IsNullOrWhiteSpace($text)) { Set-Status -Text 'Nothing to copy back' -Tone 'warn' -ResetAfterMs 1800; return }

    $pasted = $false
    $problem = "Could not reach $($target.Name). Use Copy instead."
    try {
        if (Enter-App $target.Hwnd) {
            if (-not (Select-ExternalTarget $target)) {
                $problem = 'The original text changed. Use Copy instead.'
            } else {
                $backup = Get-ClipboardBackup
                if ($backup) {
                    try {
                        [System.Windows.Forms.Clipboard]::SetText($text)
                        [System.Windows.Forms.SendKeys]::SendWait('^v')
                        $pasted = $true
                        # The app reads the clipboard in its own time
                        Start-Sleep -Milliseconds 500
                    } finally { Restore-Clipboard $backup }
                }
            }
        }
    } catch { }
    if (-not $pasted) {
        $script:Window.Activate() | Out-Null
        Set-Status -Text $problem -Tone 'warn' -ResetAfterMs 5000
        return
    }

    $arrived = $true
    if ($target.Element) {
        try {
            $box = Read-TextBox $target.Element
            $arrived = ($box.All -replace '\s', '').Contains(($text -replace '\s', ''))
            # Lets a later, improved version replace this one
            if ($target.Whole) { $target.Text = $box.All }
        } catch { $arrived = $false }
    }
    if ($arrived) { Set-Status -Text "Placed in $($target.Name)" -Tone 'ok' -ResetAfterMs 2800 }
    else { Set-Status -Text "Pasted. Please check $($target.Name)" -Tone 'warn' -ResetAfterMs 5000 }
}

function Copy-PromptBox {
    $t = $script:PromptBox.Text
    if ([string]::IsNullOrWhiteSpace($t)) { Set-Status -Text 'Nothing to copy' -Tone 'warn' -ResetAfterMs 1400; return }
    try {
        [System.Windows.Forms.Clipboard]::SetText($t)
        $script:CopyLabel.Text = 'Copied!'
        Set-Status -Text 'Copied to clipboard' -Tone 'ok' -ResetAfterMs 1600
        $ct = New-Object System.Windows.Threading.DispatcherTimer
        $ct.Interval = [TimeSpan]::FromMilliseconds(1200)
        $ct.Add_Tick({ param($s, $e); $s.Stop(); $script:CopyLabel.Text = 'Copy' })
        $ct.Start()
    } catch {
        Set-Status -Text 'Clipboard unavailable' -Tone 'error' -ResetAfterMs 2000
    }
}

# Tray icon (uses MasterPrompter.ico if present, falls back to drawn badge)
function New-TrayIcon {
    if (Test-Path $script:IconPath) {
        try { return New-Object System.Drawing.Icon($script:IconPath) } catch { }
    }
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $bg = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 28, 29, 33))
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 92, 96, 108), 1.5)
    $g.FillEllipse($bg, 2, 2, 28, 28); $g.DrawEllipse($pen, 2, 2, 28, 28)
    $white = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 236, 238, 242))
    $pts = [System.Drawing.PointF[]]@(
        (New-Object System.Drawing.PointF(16, 6)), (New-Object System.Drawing.PointF(18.7, 13.3)),
        (New-Object System.Drawing.PointF(26, 16)), (New-Object System.Drawing.PointF(18.7, 18.7)),
        (New-Object System.Drawing.PointF(16, 26)), (New-Object System.Drawing.PointF(13.3, 18.7)),
        (New-Object System.Drawing.PointF(6, 16)), (New-Object System.Drawing.PointF(13.3, 13.3))
    )
    $g.FillPolygon($white, $pts)
    $bg.Dispose(); $pen.Dispose(); $white.Dispose(); $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

# Work area of the screen the window is on, in WPF units
function Get-ScreenArea {
    $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($script:Window)).Handle
    $area = [System.Windows.Forms.Screen]::FromHandle($hwnd).WorkingArea
    $toWpf = [System.Windows.PresentationSource]::FromVisual($script:Window).CompositionTarget.TransformFromDevice
    return New-Object System.Windows.Rect(
        $toWpf.Transform((New-Object System.Windows.Point($area.Left, $area.Top))),
        $toWpf.Transform((New-Object System.Windows.Point($area.Right, $area.Bottom))))
}

function Get-NearestSide {
    $area = Get-ScreenArea
    if ($script:Window.Left + $script:Window.ActualWidth / 2 -lt $area.Left + $area.Width / 2) { return 'left' }
    return 'right'
}

function Sync-SideUI {
    $script:SideHideLabel.Text = if ((Get-NearestSide) -eq 'left') { '‹ Hide' } else { 'Hide ›' }
}

# Animates one property, then leaves the final value in place and runs the next step
function Start-Slide {
    param($Target, $Property, [double]$To, [scriptblock]$Next)
    $ms = if ([System.Windows.SystemParameters]::ClientAreaAnimation) { 170 } else { 1 }
    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation($To, [TimeSpan]::FromMilliseconds($ms))
    $slide.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
    $script:SlideStep = @{ Target = $Target; Property = $Property; To = $To; Next = $Next }
    $slide.Add_Completed({
        $step = $script:SlideStep
        $step.Target.BeginAnimation($step.Property, $null)
        $step.Target.SetValue($step.Property, $step.To)
        & $step.Next
    })
    $Target.BeginAnimation($Property, $slide)
}

function Move-SideTab {
    param([double]$Top)
    $area = $script:SideReturn.Area
    $script:Window.Top = [math]::Max($area.Top, [math]::Min($area.Bottom - $script:Window.Height, $Top))
}

function Sync-TabPinUI {
    $pinned = [bool]$script:Config.tabPinned
    $state = if ($pinned) { 'Tab is locked in place. Click to unlock.' } else { 'Tab can be dragged up and down. Click to lock.' }
    Set-PartDefault 'TabPinBtn' 'Text' $(if ($pinned) { 'Good' } else { 'Bad' })
    $script:TabPinBtn.ToolTip = $state
    [System.Windows.Automation.AutomationProperties]::SetName($script:TabPinBtn, $state)
}

# The panel slides within its own window, so it never shows up on a second screen next to this one
function Hide-ToSide {
    if ($script:SideState -ne 'open') { return }
    $script:SideState = 'moving'
    $side = Get-NearestSide
    $area = Get-ScreenArea
    $width = $script:Window.ActualWidth
    $script:SideReturn = @{
        Side = $side; Area = $area; Left = $script:Window.Left; Top = $script:Window.Top
        Width = $script:Window.Width; Height = $script:Window.Height; MinWidth = $script:Window.MinWidth; MinHeight = $script:Window.MinHeight
        EdgeLeft = if ($side -eq 'left') { $area.Left } else { $area.Right - $width }
        Offset = if ($side -eq 'left') { -$width } else { $width }
    }
    Start-Slide $script:Window ([System.Windows.Window]::LeftProperty) $script:SideReturn.EdgeLeft {
        Start-Slide $script:MainPanelSlide ([System.Windows.Media.TranslateTransform]::XProperty) $script:SideReturn.Offset {
            $r = $script:SideReturn
            $isLeft = $r.Side -eq 'left'
            $script:MainPanel.Visibility = 'Collapsed'
            $script:Window.MinWidth = 0; $script:Window.MinHeight = 0
            $script:Window.Width = 30; $script:Window.Height = 122
            $script:Window.Left = if ($isLeft) { $r.Area.Left } else { $r.Area.Right - 30 }
            Move-SideTab $(if ($null -ne $script:Config.tabTop) { $script:Config.tabTop } else { $r.Top + ($r.Height - 122) / 2 })
            $script:EdgeTabArrow.Text = if ($isLeft) { '›' } else { '‹' }
            $script:EdgePanel.Visibility = 'Visible'
            $script:EdgeTab.ApplyTemplate() | Out-Null
            $script:EdgeTab.Template.FindName('Bd', $script:EdgeTab).CornerRadius = if ($isLeft) {
                New-Object System.Windows.CornerRadius(0, 10, 10, 0) } else { New-Object System.Windows.CornerRadius(10, 0, 0, 10) }
            # The tab has to stay reachable, even when the window is not pinned
            $script:Window.Topmost = $true
            $script:SideState = 'hidden'
        }
    }
}

function Show-FromSide {
    if ($script:SideState -ne 'hidden') { return }
    $script:SideState = 'moving'
    $r = $script:SideReturn
    $script:EdgePanel.Visibility = 'Collapsed'
    $script:Window.Left = $r.EdgeLeft; $script:Window.Top = $r.Top
    $script:Window.Width = $r.Width; $script:Window.Height = $r.Height
    $script:Window.MinWidth = $r.MinWidth; $script:Window.MinHeight = $r.MinHeight
    $script:MainPanel.Visibility = 'Visible'
    Start-Slide $script:MainPanelSlide ([System.Windows.Media.TranslateTransform]::XProperty) 0 {
        Start-Slide $script:Window ([System.Windows.Window]::LeftProperty) $script:SideReturn.Left {
            $script:SideState = 'open'
            Sync-PinUI
            Sync-SideUI
            $script:Window.Activate() | Out-Null
            $script:PromptBox.Focus() | Out-Null
        }
    }
}

function Toggle-MainWindow {
    if ($script:SideState -eq 'hidden' -and $script:Window.WindowState -ne [System.Windows.WindowState]::Minimized) { Show-FromSide; return }
    if ($script:Window.IsVisible -and $script:Window.WindowState -ne [System.Windows.WindowState]::Minimized) {
        $script:Window.WindowState = [System.Windows.WindowState]::Minimized
    } else {
        $script:Window.Show()
        $script:Window.WindowState = [System.Windows.WindowState]::Normal
        $script:Window.Activate() | Out-Null
        if ($script:MainHwnd -ne [IntPtr]::Zero) { [MasterPrompterNative.Win32]::SetForegroundWindow($script:MainHwnd) | Out-Null }
        $script:PromptBox.Focus() | Out-Null
    }
}

$script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
$script:NotifyIcon.Icon = New-TrayIcon
$script:NotifyIcon.Text = 'Master Prompter (Ctrl+Alt+P)'
$script:NotifyIcon.Visible = $true

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miToggle = $trayMenu.Items.Add('Show or hide (Ctrl+Alt+P)')
$miModels = $trayMenu.Items.Add('Models and API keys...')
$miCats = $trayMenu.Items.Add('Categories...')
$miTheme = $trayMenu.Items.Add('Theme and colors...')
$miTheme.Add_Click({ Open-ThemeWindow })
$trayMenu.Items.Add('-') | Out-Null
$miExit = $trayMenu.Items.Add('Exit')
$miToggle.Add_Click({ Toggle-MainWindow })
$miModels.Add_Click({ Open-ManageModelsModal })
$miCats.Add_Click({ Open-ManageCategoriesModal })
$miExit.Add_Click({ $script:Window.Close() })
$script:NotifyIcon.ContextMenuStrip = $trayMenu
$script:NotifyIcon.Add_MouseClick({ param($s, $e); if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Toggle-MainWindow } })

# Global crash guard
$script:Window.Dispatcher.Add_UnhandledException({
    param($s, $e)
    $e.Handled = $true
    try {
        $msg = "$(Get-Date -Format 's') | $($e.Exception.ToString())`r`n"
        [System.IO.File]::AppendAllText($script:ErrorLogPath, $msg, $script:Utf8NoBom)
    } catch { }
    try { Save-DraftText } catch { }
    try { Set-Status -Text "Error: $($e.Exception.Message)" -Tone 'error' -ResetAfterMs 6000 } catch { }
})

# Populate UI
Sync-PinUI
Sync-AssistUI
Populate-CategoryCombo
Populate-ModelCombo
Update-SuggestionPanel

# Main Window Event Wiring
$script:CategoryCombo.Add_SelectionChanged({
    if ($script:SuppressCategoryChange) { return }
    $sel = $script:CategoryCombo.SelectedItem
    if (-not $sel -or -not ($sel -is [System.Windows.Controls.ComboBoxItem])) { return }
    $tag = [string]$sel.Tag
    if ($tag -eq 'action|create') {
        $prevCat = $script:Config.activeCategoryId
        Open-CategoryModal -FallbackCategoryId $prevCat
    } elseif ($tag -eq 'action|manage') {
        Open-ManageCategoriesModal
        Populate-CategoryCombo
        Update-SuggestionPanel
    } elseif ($tag.StartsWith('cat|')) {
        $script:Config.activeCategoryId = $tag.Substring(4)
        Save-Config
        Update-SuggestionPanel
    }
})

$script:ModelCombo.Add_SelectionChanged({
    if ($script:SuppressModelChange -or $script:IsBusy) { return }
    $sel = $script:ModelCombo.SelectedItem
    if (-not $sel -or -not ($sel -is [System.Windows.Controls.ComboBoxItem])) { return }
    $tag = [string]$sel.Tag
    if ($tag -eq 'action|newmodel') {
        Open-ModelModal | Out-Null
    } elseif ($tag.StartsWith('model|')) {
        $script:Config.activeModelId = $tag.Substring(6)
        Save-Config
        $am = Get-ActiveModel
        if ($am) {
            Set-Status -Text "Active: $($am.displayName) " -Tone 'default' -ResetAfterMs 1800
        }
        Sync-ActionButtonUI
    }
})

$script:PromptBox.Add_TextChanged({
    $script:PlaceholderText.Visibility = if ([string]::IsNullOrEmpty($script:PromptBox.Text)) { 'Visible' } else { 'Collapsed' }
    if ($script:DraftSaveTimer) { $script:DraftSaveTimer.Stop() }
    $dt = New-Object System.Windows.Threading.DispatcherTimer
    $dt.Interval = [TimeSpan]::FromMilliseconds(500)
    $dt.Add_Tick({
        param($s, $e)
        $s.Stop()
        Save-DraftText
        if ($script:AssistVisible) {
            $script:IntentLabel.Text = Detect-LocalIntent -DraftText $script:PromptBox.Text -Category (Get-ActiveCategory)
        }
    })
    $script:DraftSaveTimer = $dt
    $dt.Start()
})

$script:PromptBox.Add_Loaded({
    $script:PromptBox.ApplyTemplate()
    $part = $script:PromptBox.Template.FindName('PART_ContentHost', $script:PromptBox)
    if ($part -is [System.Windows.Controls.ScrollViewer]) {
        $script:PromptScrollViewer = $part
    } elseif ($part) {
        $script:PromptScrollViewer = Find-DescendantScrollViewer $part
    }
})

$script:PromptBox.Add_PreviewMouseWheel({
    param($s, $e)
    if (-not $script:PromptScrollViewer -or $script:PromptScrollViewer.ScrollableHeight -le 0) { return }
    $e.Handled = $true
    $wheelLines = [System.Windows.SystemParameters]::WheelScrollLines
    if ($wheelLines -le 0) { $wheelLines = 8 }
    $wheelLines = [math]::Min(8, [math]::Max(1, $wheelLines))
    $baseOffset = if ($script:PromptScrollTimer -and $script:PromptScrollTimer.IsEnabled) { $script:PromptScrollTarget } else { $script:PromptScrollViewer.VerticalOffset }
    $distance = ([math]::Abs([double]$e.Delta) / 120.0) * $wheelLines * 18.0
    if ($e.Delta -gt 0) { $baseOffset -= $distance } else { $baseOffset += $distance }
    $script:PromptScrollTarget = [math]::Max(0, [math]::Min($script:PromptScrollViewer.ScrollableHeight, $baseOffset))
    Start-SmoothPromptScroll
})

$script:PromptBox.Add_PreviewKeyDown({
    param($s, $e)
    $mods = [System.Windows.Input.Keyboard]::Modifiers
    if ($e.Key -eq [System.Windows.Input.Key]::Enter -and ($mods -band [System.Windows.Input.ModifierKeys]::Control)) {
        $e.Handled = $true
        Start-Enhance
    }
})

$script:HeaderBar.Add_MouseLeftButtonDown({
    try { $script:Window.DragMove() } catch { }
    $script:Config.window.left = [math]::Round($script:Window.Left, 0)
    $script:Config.window.top = [math]::Round($script:Window.Top, 0)
    Save-Config
    Sync-SideUI
})

$script:ResizeThumb.Add_DragDelta({
    param($s, $e)
    $nw = $script:Window.Width + $e.HorizontalChange
    $nh = $script:Window.Height + $e.VerticalChange
    if ($nw -ge $script:Window.MinWidth -and $nw -le 1200) { $script:Window.Width = $nw }
    if ($nh -ge $script:Window.MinHeight -and $nh -le 760) { $script:Window.Height = $nh }
    Sync-ActionButtonUI
})

$script:ResizeThumb.Add_DragCompleted({
    $script:Config.window.width = [math]::Round($script:Window.Width, 0)
    $script:Config.window.height = [math]::Round($script:Window.Height, 0)
    Save-Config
})

$script:Window.Add_SizeChanged({
    Sync-ActionButtonUI
    if ($script:SnowEnabled) { Update-SnowClip }
})

function Switch-Snow {
    $script:SnowEnabled = -not $script:SnowEnabled
    $script:Config.snowEnabled = $script:SnowEnabled
    Save-Config
    Sync-SnowUI
    if ($script:SnowEnabled) {
        Set-Status -Text 'Snow on' -Tone 'default' -ResetAfterMs 1200
    } else {
        Set-Status -Text 'Snow off' -Tone 'default' -ResetAfterMs 1200
    }
}
$script:SnowToggleBtn.Add_Click({ Switch-Snow })

# The window grows for the Assist panel, so the text keeps its space
function Switch-Assist {
    $script:AssistVisible = -not $script:AssistVisible
    $change = if ($script:AssistVisible) { 94 } else { -94 }
    $script:Window.Height = [math]::Max($script:Window.MinHeight, $script:Window.Height + $change)
    # Near the bottom of the screen the window moves up, so its buttons stay visible
    $area = Get-ScreenArea
    $script:Window.Top = [math]::Max($area.Top, [math]::Min($script:Window.Top, $area.Bottom - $script:Window.Height))
    $script:Config.window.height = [math]::Round($script:Window.Height, 0)
    $script:Config.assistVisible = $script:AssistVisible
    Save-Config
    Sync-AssistUI
    if ($script:AssistVisible) { Update-SuggestionPanel }
}
$script:AssistToggleBtn.Add_Click({ Switch-Assist })
$script:DismissAssistBtn.Add_Click({ Switch-Assist })
$script:SideHideBtn.Add_Click({ Hide-ToSide })
$script:EdgeTab.Add_Click({ Show-FromSide })
$script:TabPinBtn.Add_Click({
    $script:Config.tabPinned = -not [bool]$script:Config.tabPinned
    Save-Config
    Sync-TabPinUI
})

# Dragging moves the tab along the edge; a press without movement still counts as a click
$script:EdgeTab.Add_PreviewMouseLeftButtonDown({
    $script:TabDrag = @{ StartY = [System.Windows.Forms.Cursor]::Position.Y; StartTop = $script:Window.Top; Moved = $false }
})
$script:EdgeTab.Add_PreviewMouseMove({
    param($s, $e)
    $drag = $script:TabDrag
    if (-not $drag -or $e.LeftButton -ne 'Pressed') { return }
    $pixels = [System.Windows.Forms.Cursor]::Position.Y - $drag.StartY
    if (-not $drag.Moved -and [math]::Abs($pixels) -lt 5) { return }
    $drag.Moved = $true
    if ($script:Config.tabPinned) { return }
    $scale = [System.Windows.PresentationSource]::FromVisual($script:Window).CompositionTarget.TransformFromDevice.M22
    Move-SideTab ($drag.StartTop + $pixels * $scale)
})
$script:EdgeTab.Add_PreviewMouseLeftButtonUp({
    param($s, $e)
    $moved = $script:TabDrag -and $script:TabDrag.Moved
    $script:TabDrag = $null
    if (-not $moved) { return }
    $e.Handled = $true
    $script:EdgeTab.ReleaseMouseCapture()
    if ($script:Config.tabPinned) { return }
    $script:Config.tabTop = [math]::Round($script:Window.Top, 0)
    Save-Config
})
$script:ReanalyzeBtn.Add_Click({ Update-SuggestionPanel; Set-Status -Text 'Intent updated' -Tone 'ok' -ResetAfterMs 1200 })

function Switch-Pin { $script:Config.pinned = -not [bool]$script:Config.pinned; Sync-PinUI; Save-Config }
$script:PinBtn.Add_Click({ Switch-Pin })
$script:NewModelBtn.Add_Click({ Open-ModelModal | Out-Null })
$script:ManageModelsBtn.Add_Click({ Open-SettingsMenu })

# While picking, a click chooses a part instead of pressing it
$script:Window.Add_PreviewMouseMove({
    param($s, $e)
    if (-not $script:PickMode) { return }
    $part = Find-PartAt $e.GetPosition($script:Window)
    $script:PickOutline.Visibility = if ($part) { 'Visible' } else { 'Collapsed' }
    if (-not $part) { return }
    $script:PickOutline.Margin = New-Object System.Windows.Thickness($part.Area.X, $part.Area.Y, 0, 0)
    $script:PickOutline.Width = $part.Area.Width
    $script:PickOutline.Height = $part.Area.Height
})
$script:Window.Add_PreviewMouseLeftButtonDown({
    param($s, $e)
    if (-not $script:PickMode) { return }
    $e.Handled = $true
    $part = Find-PartAt $e.GetPosition($script:Window)
    if (-not $part) { return }
    Set-PickMode $false
    Select-Part $part.Name $script:ThemeUI.Kind
    $script:ThemeUI.Window.Activate() | Out-Null
})
$script:Window.Add_PreviewKeyDown({ param($s, $e); if ($e.Key -eq 'Escape' -and $script:PickMode) { Set-PickMode $false; $e.Handled = $true } })
$script:EnhanceBtn.Add_Click({ Start-Enhance })
$script:RephraseBtn.Add_Click({ Start-Enhance -Mode 'rephrase' })
$script:ExternalRephraseBtn.Add_Click({ Start-ExternalAction -Mode 'external-rephrase' -Button $script:ExternalRephraseBtn })
$script:ExternalEnhanceBtn.Add_Click({ Start-ExternalAction -Mode 'external-enhance' -Button $script:ExternalEnhanceBtn })
$script:PutBackBtn.Add_Click({ Send-TextToApp })
foreach ($button in $script:ExternalRephraseBtn, $script:ExternalEnhanceBtn) {
    $button.Add_ToolTipOpening({
        param($s, $e)
        $source = Get-SourceApp
        $action = if ($s -eq $script:ExternalEnhanceBtn) { 'Runs Master Prompter on' } else { 'Rephrases' }
        $s.ToolTip = if ($source) { "$action the text in $($source.Name). No copying needed." } else { 'Open another app with some text first.' }
    })
}
$script:ClearBtn.Add_Click({ Clear-AllPromptText })
$script:UndoBtn.Add_Click({ Undo-LastEnhance })
$script:RedoBtn.Add_Click({ Redo-LastChange })
$script:CopyBtn.Add_Click({ Copy-PromptBox })
$script:HideBtn.Add_Click({
    $script:Window.WindowState = [System.Windows.WindowState]::Minimized
})
$script:Window.Add_StateChanged({
    if ($script:Window.WindowState -eq [System.Windows.WindowState]::Minimized) {
        # Pause snow animation while minimized (0% CPU) without closing or hiding from taskbar
        if ($script:SnowTimer) { $script:SnowTimer.Stop() }
    } else {
        if ($script:SnowEnabled -and $script:SnowTimer) { $script:SnowTimer.Start() }
    }
})
$script:CloseBtn.Add_Click({ $script:Window.Close() })

# Background job poller
$script:PollTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PollTimer.Interval = [TimeSpan]::FromMilliseconds(80)
$script:PollTimer.Add_Tick({
    if ($script:CurrentJob -and $script:CurrentJob.Handle.IsCompleted) {
        $job = $script:CurrentJob
        $enhanced = $null
        $errMsg = $null
        try {
            $res = $job.Ps.EndInvoke($job.Handle)
            if ($job.Ps.HadErrors -and $job.Ps.Streams.Error.Count -gt 0) {
                $errMsg = [string]$job.Ps.Streams.Error[0].Exception.Message
            } elseif ($res -and $res.Count -gt 0) {
                $enhanced = [string]$res[$res.Count - 1]
            } else {
                $errMsg = 'Model returned empty output.'
            }
        } catch {
            # The reason itself, without PowerShell's "Exception calling EndInvoke" around it
            $errMsg = $_.Exception.GetBaseException().Message
        } finally {
            Dispose-CurrentJob
            $script:IsBusy = $false
            $script:ModelCombo.IsEnabled = $true
            $script:PromptBox.IsReadOnly = $false
            Sync-ActionButtonUI
        }

        if ($errMsg) {
            # Nothing changed, so there is nothing to undo
            if ($script:EnhanceMode -notlike 'external-*' -and $script:UndoStack.Count -gt 0) { $script:UndoStack.Pop() | Out-Null; Sync-ActionButtonUI }
            Set-Status -Text $errMsg -Tone 'error' -ResetAfterMs 5500
        } elseif ($enhanced) {
            $script:PromptBox.Text = $enhanced
            $caretIndex = [math]::Min([math]::Max(0, [int]$script:EnhanceCaretIndex), $enhanced.Length)
            $script:PromptBox.CaretIndex = $caretIndex
            if ($script:EnhanceSelectionLength -gt 0) {
                $selectionStart = [math]::Min([math]::Max(0, [int]$script:EnhanceSelectionStart), $enhanced.Length)
                $selectionLength = [math]::Min([int]$script:EnhanceSelectionLength, $enhanced.Length - $selectionStart)
                $script:PromptBox.Select($selectionStart, $selectionLength)
            }
            $script:PromptBox.Focus() | Out-Null
            Save-DraftText
            $doneText = switch ($script:EnhanceMode) {
                'rephrase' { 'Rephrased — original available via Undo' }
                { $_ -like 'external-*' } { 'Ready — use Copy Back to App' }
                default { 'Enhanced — nothing sent (↩ to undo)' }
            }
            Set-Status -Text $doneText -Tone 'ok' -ResetAfterMs 2800
            # Respects the Windows setting that turns animations off
            if ([System.Windows.SystemParameters]::ClientAreaAnimation) { Show-DoneGlow }
        }
    }
})

# Register Ctrl+Alt+P hotkey
$script:Window.Add_SourceInitialized({
    $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:Window)
    $script:MainHwnd = $helper.Handle
    $hwndSource = [System.Windows.Interop.HwndSource]::FromHwnd($script:MainHwnd)
    $hwndSource.AddHook([System.Windows.Interop.HwndSourceHook]{
        param([IntPtr]$hwnd, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
        if ($msg -eq [MasterPrompterNative.Win32]::WM_HOTKEY -and $wParam.ToInt32() -eq $script:HotKeyId) {
            $handled.Value = $true
            Toggle-MainWindow
        }
        return [IntPtr]::Zero
    })
    $registered = [MasterPrompterNative.Win32]::RegisterHotKey(
        $script:MainHwnd,
        $script:HotKeyId,
        ([MasterPrompterNative.Win32]::MOD_CONTROL -bor [MasterPrompterNative.Win32]::MOD_ALT -bor [MasterPrompterNative.Win32]::MOD_NOREPEAT),
        [MasterPrompterNative.Win32]::VK_P
    )
    if (-not $registered -and -not $script:BootWarning) { $script:BootWarning = 'Ctrl+Alt+P is used by another program, so it will not work here.' }
})

$script:Window.Add_Loaded({
    Load-DraftText
    $script:PollTimer.Start()
    Sync-ActionButtonUI
    Sync-SideUI
    Sync-TabPinUI
    Update-SuggestionPanel
    Sync-SnowUI
    $script:PromptBox.Focus() | Out-Null
    $script:Started = $true
    if ($script:BootWarning) {
        Set-Status -Text $script:BootWarning -Tone 'warn' -ResetAfterMs 4200
    }
    if (@($script:Config.models).Count -eq 0) {
        Open-ModelModal -IsFirstLaunch | Out-Null
    }
    $script:Window.Dispatcher.BeginInvoke([Action]{ Show-TaskbarQuestion }, [System.Windows.Threading.DispatcherPriority]::ApplicationIdle) | Out-Null
})

$script:Window.Add_Closed({
    Save-DraftText
    $script:PollTimer.Stop()
    if ($script:StatusResetTimer) { $script:StatusResetTimer.Stop() }
    if ($script:DraftSaveTimer) { $script:DraftSaveTimer.Stop() }
    Stop-Snow
    Dispose-CurrentJob
    if ($script:MainHwnd -ne [IntPtr]::Zero) {
        [MasterPrompterNative.Win32]::UnregisterHotKey($script:MainHwnd, $script:HotKeyId) | Out-Null
    }
    if ($script:NotifyIcon) {
        $script:NotifyIcon.Visible = $false
        $script:NotifyIcon.Dispose()
    }
    try { $script:Mutex.ReleaseMutex(); $script:Mutex.Dispose() } catch { }
})

$script:Window.ShowDialog() | Out-Null
