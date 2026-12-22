//
//  WorkbenchLanguages.swift
//  ExcalidrawZ
//
//  Which highlight.js grammar a file gets: by file name, by extension, by a
//  `#!` line or an XML/HTML prolog, and by the info string of a Markdown fence.
//  The names are the ones the highlight.js build inside Highlightr registers
//  (v11.11); an unknown name only means no colors, never a failure.
//

import Foundation

enum WorkbenchLanguage {
    /// File extension → highlight.js language.
    static let byExtension: [String: String] = [
        // Apple / systems
        "swift": "swift", "m": "objectivec", "mm": "objectivec", "h": "c", "c": "c",
        "cpp": "cpp", "cc": "cpp", "cxx": "cpp", "hpp": "cpp", "hh": "cpp", "hxx": "cpp",
        "cu": "cpp", "cuh": "cpp", "ino": "arduino", "metal": "cpp",
        "rs": "rust", "go": "go", "zig": "rust", "d": "d", "nim": "nim", "v": "verilog", "sv": "verilog",
        "vhd": "vhdl", "vhdl": "vhdl", "cr": "crystal", "vala": "vala", "wat": "wasm", "wast": "wasm",
        "s": "x86asm", "asm": "x86asm", "ll": "llvm",
        // JVM / .NET
        "java": "java", "kt": "kotlin", "kts": "kotlin", "scala": "scala", "sc": "scala",
        "groovy": "groovy", "gradle": "gradle", "clj": "clojure", "cljs": "clojure", "cljc": "clojure",
        "cs": "csharp", "fs": "fsharp", "fsx": "fsharp", "vb": "vbnet", "vbs": "vbscript",
        // Scripting
        "py": "python", "pyw": "python", "pyi": "python", "rb": "ruby", "rake": "ruby", "gemspec": "ruby",
        "php": "php", "pl": "perl", "pm": "perl", "lua": "lua", "r": "r", "jl": "julia", "tcl": "tcl",
        "ex": "elixir", "exs": "elixir", "erl": "erlang", "hrl": "erlang", "hs": "haskell",
        "lhs": "haskell", "ml": "ocaml", "mli": "ocaml", "elm": "elm", "dart": "dart",
        "coffee": "coffeescript", "ls": "livescript", "cmake": "cmake", "nix": "nix",
        "sh": "bash", "bash": "bash", "zsh": "bash", "fish": "bash", "ksh": "bash", "env": "bash",
        "ps1": "powershell", "psm1": "powershell", "psd1": "powershell", "bat": "dos", "cmd": "dos",
        "awk": "awk", "vim": "vim", "lisp": "lisp", "el": "lisp", "scm": "scheme", "rkt": "scheme",
        "sml": "sml", "m4": "bash", "mk": "makefile", "mak": "makefile",
        // Web
        "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascript",
        "ts": "typescript", "mts": "typescript", "cts": "typescript", "tsx": "typescript",
        "html": "xml", "htm": "xml", "xhtml": "xml", "xml": "xml", "xsl": "xml", "xslt": "xml",
        "xsd": "xml", "plist": "xml", "svg": "xml", "rss": "xml", "atom": "xml", "storyboard": "xml",
        "xib": "xml", "csproj": "xml", "vcxproj": "xml", "pbxproj": "javascript", "vue": "xml",
        "svelte": "xml", "astro": "xml", "css": "css", "scss": "scss", "sass": "scss", "less": "less",
        "styl": "stylus", "hbs": "handlebars", "handlebars": "handlebars", "mustache": "handlebars",
        "twig": "twig", "erb": "erb", "haml": "haml", "graphql": "graphql", "gql": "graphql",
        "wxml": "xml", "wxss": "css",
        // Data / config
        "json": "json", "jsonc": "json", "json5": "json", "geojson": "json", "webmanifest": "json",
        "yml": "yaml", "yaml": "yaml", "toml": "ini", "ini": "ini", "cfg": "ini", "conf": "nginx",
        "properties": "properties", "service": "ini", "desktop": "ini", "editorconfig": "ini",
        "proto": "protobuf", "thrift": "thrift", "tf": "ruby", "tfvars": "ruby", "hcl": "ruby",
        "sql": "sql", "psql": "pgsql", "gitattributes": "bash", "gitconfig": "ini",
        "dockerfile": "dockerfile", "makefile": "makefile", "diff": "diff", "patch": "diff",
        "tex": "latex", "sty": "latex", "cls": "latex", "bib": "latex", "md": "markdown",
        "adoc": "asciidoc", "asciidoc": "asciidoc", "http": "http", "rest": "http", "csv": "plaintext",
        "gd": "python", "glsl": "glsl", "vert": "glsl", "frag": "glsl", "wgsl": "glsl", "hlsl": "glsl",
        "scad": "openscad", "gcode": "gcode", "ahk": "autohotkey", "pas": "delphi", "dpr": "delphi",
        "f90": "fortran", "f95": "fortran", "f03": "fortran", "for": "fortran", "m3u8": "plaintext",
        "feature": "gherkin", "pp": "puppet", "rego": "plaintext", "sol": "javascript",
    ]

    /// Whole file names that carry no (useful) extension.
    static let byFileName: [String: String] = [
        "dockerfile": "dockerfile", "containerfile": "dockerfile", "makefile": "makefile",
        "gnumakefile": "makefile", "caddyfile": "nginx", "nginx.conf": "nginx", "cmakelists.txt": "cmake",
        "gemfile": "ruby", "rakefile": "ruby", "podfile": "ruby", "fastfile": "ruby", "vagrantfile": "ruby",
        "brewfile": "ruby", "jenkinsfile": "groovy", "build.gradle": "gradle", "settings.gradle": "gradle",
        "package.swift": "swift", "cartfile": "plaintext", "procfile": "bash",
        ".bashrc": "bash", ".zshrc": "bash", ".profile": "bash", ".bash_profile": "bash", ".zprofile": "bash",
        ".env": "bash", ".envrc": "bash", ".bash_aliases": "bash", ".gitconfig": "ini", ".gitignore": "bash",
        ".editorconfig": "ini", ".npmrc": "ini", ".vimrc": "vim", ".babelrc": "json", ".eslintrc": "json",
        ".prettierrc": "json", "tsconfig.json": "json", "authorized_keys": "plaintext",
        "sshd_config": "apache", "ssh_config": "apache", "hosts": "plaintext", "crontab": "bash",
        "requirements.txt": "plaintext", "go.mod": "go", "go.sum": "plaintext",
    ]

    /// Names used in ```fences``` that are not the grammar's own name or alias.
    private static let fenceAliases: [String: String] = [
        "sh": "bash", "shell": "bash", "zsh": "bash", "console": "bash", "terminal": "bash",
        "yml": "yaml", "js": "javascript", "node": "javascript", "ts": "typescript", "py": "python",
        "python3": "python", "rb": "ruby", "rs": "rust", "kt": "kotlin", "objc": "objectivec",
        "obj-c": "objectivec", "c++": "cpp", "c#": "csharp", "cs": "csharp", "f#": "fsharp",
        "html": "xml", "vue": "xml", "svg": "xml", "toml": "ini", "tf": "ruby", "hcl": "ruby",
        "jsonc": "json", "json5": "json", "ps1": "powershell", "bat": "dos", "proto": "protobuf",
        "docker": "dockerfile", "tex": "latex", "text": "plaintext", "txt": "plaintext",
    ]

    /// `nil` means "not code that gets colors".
    static func language(forFileName lowercasedName: String) -> String? {
        if let named = byFileName[lowercasedName] { return named }
        let ext = (lowercasedName as NSString).pathExtension
        if let known = byExtension[ext] { return known == "plaintext" ? nil : known }
        return nil
    }

    /// The first bytes of a file that has no recognised name: `#!/usr/bin/env python3`,
    /// `<?xml …`, `<!DOCTYPE html`, a JSON document.
    static func sniff(head: Data) -> String? {
        let text = String(decoding: head.prefix(512), as: UTF8.self)
        let trimmed = text.drop(while: { $0.isWhitespace || $0 == "\u{FEFF}" })
        if trimmed.hasPrefix("#!") {
            let line = trimmed.prefix(while: { $0 != "\n" }).lowercased()
            let interpreters: [(String, String)] = [
                ("python", "python"), ("node", "javascript"), ("deno", "typescript"), ("bun", "javascript"),
                ("ruby", "ruby"), ("perl", "perl"), ("php", "php"), ("lua", "lua"), ("rscript", "r"),
                ("swift", "swift"), ("pwsh", "powershell"), ("powershell", "powershell"), ("awk", "awk"),
                ("tclsh", "tcl"), ("bash", "bash"), ("zsh", "bash"), ("fish", "bash"), ("ksh", "bash"),
                ("dash", "bash"), ("/sh", "bash"), (" sh", "bash"),
            ]
            return interpreters.first(where: { line.contains($0.0) })?.1
        }
        if trimmed.hasPrefix("<?xml") || trimmed.lowercased().hasPrefix("<!doctype html") || trimmed.lowercased().hasPrefix("<html") {
            return "xml"
        }
        if trimmed.hasPrefix("<?php") { return "php" }
        if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")), isLikelyJSON(Substring(trimmed)) { return "json" }
        return nil
    }

    private static func isLikelyJSON(_ text: Substring) -> Bool {
        // A cheap look only: an opening brace followed by a quoted key (or a bracket
        // followed by a value), not a full parse.
        let chars = text.prefix(64).filter { !$0.isWhitespace }
        return chars.hasPrefix("{\"") || chars.hasPrefix("{}") || chars.hasPrefix("[{") || chars.hasPrefix("[\"") || chars.hasPrefix("[]")
    }

    /// The grammar for a Markdown fence's info string (```` ```swift ````).
    static func language(forFence info: String?) -> String? {
        guard let info else { return nil }
        let word = info.split(whereSeparator: { $0.isWhitespace || $0 == "{" || $0 == "," }).first.map { String($0).lowercased() } ?? ""
        guard !word.isEmpty else { return nil }
        if let alias = fenceAliases[word] { return alias == "plaintext" ? nil : alias }
        if let byExt = byExtension[word] { return byExt == "plaintext" ? nil : byExt }
        return word
    }

    private static let displayNames: [String: String] = [
        "swift": "Swift", "python": "Python", "javascript": "JavaScript", "typescript": "TypeScript",
        "json": "JSON", "yaml": "YAML", "xml": "HTML / XML", "bash": "Shell", "cpp": "C++", "c": "C",
        "csharp": "C#", "objectivec": "Objective-C", "ini": "INI / TOML", "css": "CSS", "scss": "SCSS",
        "sql": "SQL", "php": "PHP", "go": "Go", "rust": "Rust", "java": "Java", "kotlin": "Kotlin",
        "ruby": "Ruby", "lua": "Lua", "dockerfile": "Dockerfile", "makefile": "Makefile",
        "nginx": "Nginx", "markdown": "Markdown", "diff": "Diff", "protobuf": "Protocol Buffers",
        "graphql": "GraphQL", "latex": "LaTeX", "powershell": "PowerShell", "fsharp": "F#",
        "vbnet": "VB.NET", "dos": "Batch", "wasm": "WebAssembly", "glsl": "GLSL", "r": "R",
    ]

    /// "swift" → "Swift", for the header above a file.
    static func displayName(_ language: String) -> String {
        displayNames[language] ?? language.prefix(1).uppercased() + language.dropFirst()
    }
}
