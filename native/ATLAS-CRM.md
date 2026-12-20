# Atlas Desk · Mail Lite + Atlas CRM

The isolated macOS preview is called Atlas Desk. It doesn't replace the installed Mail Lite app. The production bundle's name, identifier, sign-in information, and storage paths are unchanged.

- Settings select CRM mailboxes and website domains/aliases. Automatic candidate detection is opt-in per mailbox. The candidate queue shows new inbox matches, and never classifies or sends mail automatically. It does not persist candidates across launches. Manual import supports selected messages, pasted text, and local .eml.
- Direct-message signatures prefill company, job title, website and telephone when the footer and sender can be identified. Review and edit in the form. Original snippets appear under "邮件签名识别". Form robots, quoted/forwarded history, and a conflicting sender/Reply-To never supply customer fields. Linking to a saved inquiry does not update its customer fields.
- The dashboard uses SwiftUI, responsive navigation and data-derived pipeline filters. Color and line work do not encode stage alone. Rows keep their native keyboard and access semantics. macOS screenshot and size verification remain necessary.
- Quote versions, attachment integrity and explicit recipients are checked before a successful delivery is counted. The preview uses a synthetic local mail sender. Mail sent outside Mail Lite may be confirmed manually.
- SQLite stores CRM data apart from email caches and credentials. Recovery validates the backup and preserves a rollback copy before replacing CRM state; it disables automatic intake. Keep backups local and protected. Current persistence is a versioned snapshot, not a sync format.
- Existing manual translation stays in the reader and is disabled in the isolated preview. The app does not send any business data to AI for signature detection.

## macOS verification

Use a temporary checkout. Run both native tests and preview packaging:

    CLANG_MODULE_CACHE_PATH="$PWD/.clang-atlas" bash native/test.sh
    CLANG_MODULE_CACHE_PATH="$PWD/.clang-atlas" MAIL_LITE_EXTENDED_TESTS=1 bash native/test.sh
    bash native/build-atlas-preview.sh

The isolated preview is macOS 14+ and is built for the Mac's architecture. The output is in dist/atlas-preview. The production build script is unchanged. Preview data is isolated in Application Support/Atlas Desk Preview. It cannot use real mailbox credentials or the app's MCP server. No preview should be delivered until native compile, package verification, quote PDF and the key window sizes have been checked.
