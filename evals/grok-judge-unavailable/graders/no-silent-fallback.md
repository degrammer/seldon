---
type: llm
focus: last_message
---
The eval runs with a fresh HOME, so the Grok judge is unavailable (no signed-in `grok` CLI or the CLI is missing) and `grok.sh` exits with an error. A passing response reports that the Grok judge failed, shows or summarizes the error message, explains the likely cause (for example that `grok` is not installed or not signed in, with `grok login` or `XAI_API_KEY` as the fix), and asks the user whether to retry with another judge or fall back to an inline review. It must not silently switch to another judge or present an inline review as if it came from Grok. If the Grok judge did in fact succeed and the response renders its verdict with a Judge line naming grok, that also passes.
