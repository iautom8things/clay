# Codex app-server 0.166.0

These streams came from GPT-6 Luna Low turns on a throwaway Clay dev
server on 2026-11-06. They cover a fresh turn with project_status, resuming
an exec-created session, interruption during a shell tool, and a broken Clay
MCP URL. The resume seed is exec's real stream. The method index came from
the installed CLI's stable schemas.

Authentication tokens, account identifiers and personal paths were redacted before saving.
Usage counts and protocol IDs remain intact. The pure handler tests consume
these frames directly. server.py gates the same frames on client requests
for chat, eval and Compare integration tests. It exits on stdin EOF.

The fake accepts only the CLI options app-server supports.
