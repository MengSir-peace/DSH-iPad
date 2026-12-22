# Workbench editor engine

The iPad remote workbench edits files with an embedded VS Code engine
(monaco-vscode-api). Its build output goes to `dist/` here and is not committed.

Build it from the repository root:

    cd WorkbenchEditor && npm install && NODE_OPTIONS=--max-old-space-size=8192 npx vite build

Without `dist/`, the workbench falls back to its native read-only previews.
