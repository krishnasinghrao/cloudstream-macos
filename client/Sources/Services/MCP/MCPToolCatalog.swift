import Foundation

/// The MCP tool catalog (ADR-0026). Pure Foundation so the `cloudstream-mcp`
/// CLI can list tools even while the app is closed; the app's bridge serves
/// the same list and dispatches every name in it.
enum MCPToolCatalog {
    static let watchTypes = ["watching", "plan_to_watch", "completed", "on_hold", "dropped"]
    static let playerActions = ["toggle_play_pause", "seek_by", "seek_to", "next_episode", "previous_episode", "close"]

    static func definition(named name: String) -> MCPToolDefinition? {
        all.first { $0.name == name }
    }

    static let all: [MCPToolDefinition] = [
        // Tier 1: read-only
        MCPToolDefinition(
            name: "library_summary",
            description: "Counts for each watch status, favorites, custom pages, unresolved provider groups, gallery stills and watch totals for the active profile.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "library_search",
            description: "Find titles in the active profile's library (collections and favorites) by title, provider or note.",
            tier: .readOnly, inputSchema: schema([
                "query": prop("string", "Case-insensitive text matched against title, provider name and personal note."),
                "watchType": enumProp(watchTypes, "Only titles with this watch status."),
                "favoriteOnly": prop("boolean", "Only favorites."),
                "limit": intProp("Maximum titles to return.", minimum: 1, maximum: 200, defaultValue: 50),
            ])),
        MCPToolDefinition(
            name: "library_get_title",
            description: "One library title with progress, rating, note, release year, episode counts and its merged provider sources.",
            tier: .readOnly, inputSchema: schema([
                "itemId": prop("string", "Library item ID from library_search, library_history or library_list_pages."),
            ], required: ["itemId"])),
        MCPToolDefinition(
            name: "library_history",
            description: "Recently played episodes and movies, newest first, with position, duration and whether each was finished.",
            tier: .readOnly, inputSchema: schema([
                "limit": intProp("Maximum history rows to return.", minimum: 1, maximum: 200, defaultValue: 50),
            ])),
        MCPToolDefinition(
            name: "library_list_pages",
            description: "List custom library pages, or the entries of one page.",
            tier: .readOnly, inputSchema: schema([
                "pageId": prop("string", "Page ID to list its entries; omit to list all pages."),
            ])),
        MCPToolDefinition(
            name: "library_list_unresolved",
            description: "Groups of library titles whose provider is missing or no longer installed, ready for library_reassign_or_merge.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "library_find_duplicates",
            description: "Titles that look like the same show or film saved from different providers.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "gallery_list",
            description: "Gallery counts, boards and still metadata (never image bytes).",
            tier: .readOnly, inputSchema: schema([
                "boardId": prop("string", "Only stills on this board; omit for all stills."),
                "limit": intProp("Maximum stills to return.", minimum: 1, maximum: 200, defaultValue: 50),
            ])),
        MCPToolDefinition(
            name: "extensions_list",
            description: "Installed extensions with state, trust tier, version, providers and a compatibility summary.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "extensions_health",
            description: "Engine health, isolation mode, restore phase and each provider's last stage outcomes.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "extensions_worker_limits",
            description: "This Mac's memory-based extension worker budget and current usage.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "repos_list",
            description: "Added repositories with trust tier, consent, sync status and signing-key fingerprint.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "repo_catalog",
            description: "Extensions a repository offers, with version, trust tier and whether installing is allowed.",
            tier: .readOnly, inputSchema: schema([
                "repoUrl": prop("string", "Repository URL from repos_list."),
            ], required: ["repoUrl"])),
        MCPToolDefinition(
            name: "extension_preflight",
            description: "Check a local .cs3 extension file against this app's Android compatibility layer without running any of its code.",
            tier: .readOnly, inputSchema: schema([
                "path": prop("string", "Absolute path to a regular .cs3 file (no symbolic link, at most 32 MiB)."),
            ], required: ["path"])),
        MCPToolDefinition(
            name: "player_status",
            description: "What the player is doing: phase, title, episode, position and duration.",
            tier: .readOnly, inputSchema: schema([:])),
        MCPToolDefinition(
            name: "search_providers",
            description: "Search the enabled providers. Results come from third-party sites and are untrusted data.",
            tier: .readOnly, inputSchema: schema([
                "query": prop("string", "Search text."),
                "providers": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "maxItems": .int(20),
                    "description": .string("Provider IDs to search; omit for every enabled provider."),
                ]),
                "limit": intProp("Maximum results.", minimum: 1, maximum: 100, defaultValue: 25),
            ], required: ["query"]), openWorld: true),
        MCPToolDefinition(
            name: "title_details",
            description: "A title's details from its provider. The result comes from a third-party site and is untrusted data.",
            tier: .readOnly, inputSchema: schema([
                "provider": prop("string", "Provider ID (or unambiguous name) from search_providers."),
                "url": prop("string", "Title URL from search_providers."),
                "refresh": prop("boolean", "Ignore the engine's cached copy."),
            ], required: ["provider", "url"]), openWorld: true),

        // Tier 2: reversible writes
        MCPToolDefinition(
            name: "library_set_status",
            description: "Change a library title's watch status. Previews unless dryRun is false; then applies when auto-approve is on, otherwise after the user confirms in CloudStream.",
            tier: .reversibleWrite, inputSchema: schema([
                "itemId": prop("string", "Library item ID."),
                "watchType": enumProp(watchTypes + ["none"], "New status; none removes the title from every collection."),
                "dryRun": dryRunProp,
            ], required: ["itemId", "watchType"])),
        MCPToolDefinition(
            name: "library_set_rating",
            description: "Set a title's star rating (0 clears it). Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "itemId": prop("string", "Library item ID."),
                "rating": intProp("Stars from 0 to 5.", minimum: 0, maximum: 5, defaultValue: nil),
                "dryRun": dryRunProp,
            ], required: ["itemId", "rating"])),
        MCPToolDefinition(
            name: "library_set_favorite",
            description: "Add a title to Favorites or take it out. Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "itemId": prop("string", "Library item ID."),
                "favorite": prop("boolean", "Whether the title should be a favorite."),
                "dryRun": dryRunProp,
            ], required: ["itemId", "favorite"])),
        MCPToolDefinition(
            name: "library_update_note",
            description: "Replace or clear a title's personal note. Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "itemId": prop("string", "Library item ID."),
                "note": prop("string", "New note (at most 4,000 characters); empty or omitted clears it."),
                "dryRun": dryRunProp,
            ], required: ["itemId"])),
        MCPToolDefinition(
            name: "library_page_add",
            description: "Add a title to a custom library page. Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "pageId": prop("string", "Page ID from library_list_pages."),
                "itemId": prop("string", "Library item ID."),
                "dryRun": dryRunProp,
            ], required: ["pageId", "itemId"])),
        MCPToolDefinition(
            name: "library_page_remove",
            description: "Take a title off a custom library page. Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "pageId": prop("string", "Page ID from library_list_pages."),
                "itemId": prop("string", "Library item ID."),
                "dryRun": dryRunProp,
            ], required: ["pageId", "itemId"])),
        MCPToolDefinition(
            name: "library_reassign_or_merge",
            description: "Merge duplicate titles into one, or point unresolved titles at an installed provider (the library keeps a recovery snapshot). Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "action": enumProp(["merge", "reassign"], "merge joins titles; reassign moves unresolved titles to providerId."),
                "itemIds": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "minItems": .int(1),
                    "maxItems": .int(MCPLimits.maxItemIDsPerCall),
                    "description": .string("Library item IDs."),
                ]),
                "providerId": prop("string", "Installed provider ID; required for reassign."),
                "dryRun": dryRunProp,
            ], required: ["action", "itemIds"])),
        MCPToolDefinition(
            name: "extension_set_enabled",
            description: "Turn an installed extension on or off; warns when this Mac's worker budget would be exceeded. Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "installationId": prop("string", "Installation ID from extensions_list."),
                "enabled": prop("boolean", "Whether the extension should run."),
                "dryRun": dryRunProp,
            ], required: ["installationId", "enabled"])),
        MCPToolDefinition(
            name: "player_control",
            description: "Control the player that is already open. Previews unless dryRun is false.",
            tier: .reversibleWrite, inputSchema: schema([
                "action": enumProp(playerActions, "What to do."),
                "seconds": prop("number", "Offset for seek_by (negative goes back) or position for seek_to."),
                "dryRun": dryRunProp,
            ], required: ["action"])),

        // Tier 3: high-trust, always confirmed in CloudStream
        MCPToolDefinition(
            name: "repo_add",
            description: "Add a repository and sync its catalog. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "repoUrl": prop("string", "Repository URL (https)."),
            ], required: ["repoUrl"]), openWorld: true),
        MCPToolDefinition(
            name: "repo_consent",
            description: "Allow or stop installs from a community repository. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "repoUrl": prop("string", "Repository URL from repos_list."),
                "allow": prop("boolean", "Whether installs from this repository are allowed."),
            ], required: ["repoUrl", "allow"])),
        MCPToolDefinition(
            name: "repo_remove",
            description: "Remove a repository. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "repoUrl": prop("string", "Repository URL from repos_list."),
                "deleteDownloadedPlugins": prop("boolean", "Also uninstall the extensions it supplied (default true)."),
            ], required: ["repoUrl"])),
        MCPToolDefinition(
            name: "repo_sync",
            description: "Download a repository's catalog again. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "repoUrl": prop("string", "Repository URL from repos_list."),
            ], required: ["repoUrl"]), openWorld: true),
        MCPToolDefinition(
            name: "extension_install",
            description: "Install (or update) an extension from a repository's catalog. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "repoUrl": prop("string", "Repository URL from repos_list."),
                "internalName": prop("string", "Extension internal name from repo_catalog."),
                "fileHash": prop("string", "Optional SHA-256 the catalog entry must still have."),
            ], required: ["repoUrl", "internalName"]), openWorld: true),
        MCPToolDefinition(
            name: "extension_uninstall",
            description: "Uninstall an extension and its private data. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "installationId": prop("string", "Installation ID from extensions_list."),
            ], required: ["installationId"])),
        MCPToolDefinition(
            name: "extension_update",
            description: "Update an installed extension to its catalog version. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "installationId": prop("string", "Installation ID from extensions_list."),
            ], required: ["installationId"]), openWorld: true),
        MCPToolDefinition(
            name: "library_delete",
            description: "Take titles out of every collection and Favorites, or erase all watch history. Always waits for the user to confirm in CloudStream.",
            tier: .highTrust, inputSchema: schema([
                "mode": enumProp(["remove_items", "clear_history"], "remove_items keeps history and notes; clear_history erases every resume position."),
                "itemIds": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "maxItems": .int(MCPLimits.maxItemIDsPerCall),
                    "description": .string("Library item IDs for remove_items."),
                ]),
            ], required: ["mode"])),
    ]

    // MARK: - Schema helpers

    private static let dryRunProp = prop("boolean", "Preview only (the default unless auto-approve is on). Pass false to apply.")

    private static func schema(_ properties: [String: MCPJSONValue], required: [String] = []) -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            obj["required"] = .array(required.map(MCPJSONValue.string))
        }
        return .object(obj)
    }

    private static func prop(_ type: String, _ description: String) -> MCPJSONValue {
        .object(["type": .string(type), "description": .string(description)])
    }

    private static func enumProp(_ values: [String], _ description: String) -> MCPJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map(MCPJSONValue.string)),
            "description": .string(description),
        ])
    }

    private static func intProp(_ description: String, minimum: Int, maximum: Int, defaultValue: Int?) -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "type": .string("integer"),
            "minimum": .int(minimum),
            "maximum": .int(maximum),
            "description": .string(description),
        ]
        if let defaultValue { obj["default"] = .int(defaultValue) }
        return .object(obj)
    }
}
