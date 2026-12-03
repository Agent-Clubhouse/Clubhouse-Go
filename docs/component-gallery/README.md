# Component gallery

Launch a Debug build with `--companion-component-gallery`. The gallery constructs only an in-memory sample service. It does not load pairings, saved preferences, or personal conversations. Gallery settings change the theme, appearance, text size (Large or AX3), contrast and displayed component without saving them. The bottom controls cycle or reset the screenshot matrix; the stack icon cycles components.

The gallery uses Go’s shared views directly: header identity and context pills, composer controls and idle/working/sleeping/slash/pending states, chips and button styles, reconnect banner, user/assistant/system messages, tools and folded tool groups, approvals and questions, and Markdown code/table blocks. It also presents the actual context, wake, agent details, agent settings, new-agent, desktop update, project information, terminal-link, decision-review and code sheets. Every action targets fictional sample data. Pairing, discovery and feedback collection are not started.

`CompanionComponentGalleryUITests/testGalleryCapturesEveryBundledThemeAndComponent` attaches the default theme plus all 48 bundled desktop palettes in light/dark at Large/AX3 (196 combinations), high-contrast light/dark examples, and every component in both appearances. It checks the rendered contrast trait after switching to high contrast. Full-resolution captures remain in the `.xcresult` attachments. The small JPEG selection here is for PR review only; it is not a golden-image assertion.

The theme fixture provenance is retained in the generated DEBUG-only Swift file. After updating `Tests/Fixtures/DesktopThemes/builtin-palettes.json`, regenerate it with:

```sh
python3 scripts/fixtures/generate-component-gallery-themes.py
```

Gallery components deliberately inherit current shared styling, so changes in other design-review lanes appear here without copying their implementation.
