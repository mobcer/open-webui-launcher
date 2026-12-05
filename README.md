# Open WebUI Launcher

A Windows PowerShell menu for starting, debugging, and maintaining a local [Open WebUI](https://github.com/open-webui/open-webui) install that runs from a pip virtual environment.

## Features

- **Start modes:** normal, kick start (opens the browser), debug, and a separate safe test instance
- **Quick restart:** frees port 8080 if a stale Python process is holding it
- **Status:** server version, file processing queue, latest log summary
- **Maintenance:** clear stuck uploads, watch a filtered log, stop the server
- **Diagnostics:** check connectivity to the tokenizer, Hugging Face, and search hosts
- **RAG settings:** apply recommended chunking, splitter, and hybrid-search settings through the API

Each server runs in its own window, so the menu stays available.

## Requirements

- Windows with PowerShell 5.1 or later
- Open WebUI installed in a virtual environment at `F:\llm\open-webui\venv`
- An API key from Open WebUI (Settings → Account → API Keys)

## Setup

1. Save the script as `F:\llm\owui-launcher.ps1`.
2. Store your API key in a file that stays out of version control:
   ```powershell
   Set-Content F:\llm\open-webui\.apikey "sk-your-key-here"
   ```
3. Allow local scripts to run (once):
   ```powershell
   Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
   ```

## Usage

Open the menu:

```powershell
.\owui-launcher.ps1
```

Or run a mode directly:

```powershell
.\owui-launcher.ps1 -Mode kick
```

Available modes: `normal`, `kick`, `debug`, `safe`, `quick`, `status`, `stuck`, `tail`, `stop`, `network`, `rag`.

## Configuration

The script looks for Open WebUI in an `open-webui` folder next to the script. To use a different location, set the `OWUI_ROOT` environment variable:

```powershell
$env:OWUI_ROOT = "C:\path\to\open-webui"
```

| Variable | Default | Purpose |
|---|---|---|
| `$Root` | `<script folder>\open-webui` or `$env:OWUI_ROOT` | Install folder |
| `$MainPort` | `8080` | Main server port |
| `$SafePort` | `8081` | Safe test instance port |
| `$MainData` | `$Root\data` | Main data directory |
| `$SafeData` | `$Root\data-safe` | Safe instance data directory |

Logs are written to `$Root\logs`.

## Notes

- The API key is read from `.apikey` or the `OWUI_API_KEY` environment variable. Don't commit either.
- Debug mode sets `ENV=dev`, which exposes the API docs at `/docs`. Don't use it on a network-exposed server.
- Environment variable names follow the Open WebUI docs. Verify them against your version if a setting doesn't take effect.

## License

MIT
