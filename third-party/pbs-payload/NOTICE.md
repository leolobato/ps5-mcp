# PBS Payload

PBS (PlayStation Broadcast Stream) is a separate program by seregonwar and contributors:
<https://github.com/seregonwar/PBS-Payload>. It is licensed under the GNU General Public License v3.0; the
license text is in `LICENSE` next to this file.

PS5 MCP does not include, modify, or redistribute PBS. On request, `ps5mcp get-pbs` (or Load PBS in the app's
Settings) downloads one pinned upstream release directly from GitHub, checks its SHA256, and adds it to Payload
Manager's library on the console. PS5 MCP and PBS communicate only over HTTP.

| Field | Value |
| --- | --- |
| Release | `v0.4.0-beta.11` (pre-release, 2026-11-29) |
| Source commit | `b45ad67da864476f1c58b4a4f543e7932ea827a5` |
| File | `PBS-Payload-0.4.0-beta.11-ps5.elf` |
| SHA256 | `3986700ed0f2f93c126f06966ba0c128b685026a0ca58cc7018484d73ded8bbd` |
| Download | <https://github.com/seregonwar/PBS-Payload/releases/download/v0.4.0-beta.11/PBS-Payload-0.4.0-beta.11-ps5.elf> |
| Corresponding source | <https://github.com/seregonwar/PBS-Payload/tree/v0.4.0-beta.11> |

To change the pinned release, update `VERSION` and `SHA256` in `src/ps5mcp/pbs.py` and this table together.
