import { defineConfig } from 'vite'

// Builds the editor engine into the app's resources; the app serves it from a
// loopback HTTP server so ES modules, workers and webviews behave as in a browser.
export default defineConfig({
  base: './',
  build: {
    target: 'esnext',
    outDir: '../ExcalidrawZ/Resources/WorkbenchEditor/dist',
    emptyOutDir: true,
    chunkSizeWarningLimit: 20000,
    assetsInlineLimit: 0
  },
  worker: {
    format: 'es'
  },
  plugins: [
    {
      // VS Code's CSS is injected by its own code; load it as strings.
      name: 'load-vscode-css-as-string',
      enforce: 'pre',
      async resolveId(source, importer, options) {
        const resolved = await this.resolve(source, importer, options)
        if (resolved?.id.match(/node_modules\/(@codingame\/monaco-vscode|vscode|monaco-editor).*\.css$/)) {
          return { ...resolved, id: resolved.id + '?inline' }
        }
        return undefined
      }
    }
  ],
  esbuild: {
    minifySyntax: false
  }
})
