# 🧠 Second Brain — Sistema Ibrido PARA + Zettelkasten

Sistema ibrido locale per la gestione della conoscenza personale: **file Markdown standard su disco** (`vault/`) uniti a una **Web App interattiva** con editor split, preview in tempo reale, completamento automatico dei `[[wiki-link]]`, backlink bidirezionali, Daily Notes, Inbox rapida, Template e **Grafo della Conoscenza** interattivo.

## Avvio rapido

```bash
./start.sh
```

Poi apri nel browser: `http://127.0.0.1:4321`

Puoi cambiare porta impostando `PORT=4500 ./start.sh`.

## Struttura del Vault (`vault/`)

- `00_Inbox/` — Cattura rapida di idee, link, appunti e task da smistare.
- `01_Projects/` — Progetti attivi con obiettivo e scadenza.
- `02_Areas/` — Aree di responsabilità continue (salute, crescita, lavoro, finanze).
- `03_Resources/` — Base di conoscenza duratura e note atomiche Zettelkasten collegate con `[[wiki-link]]`.
- `04_Archive/` — Progetti conclusi o risorse non più attive.
- `05_Daily/` — Daily Notes giornaliere (`YYYY-MM-DD.md`).
- `06_Templates/` — Template Markdown riutilizzabili (`Daily Note`, `Progetto`, `Nota Permanente (Zettelkasten)`, `Nota Riunione`, `Cattura Rapida`).

> Tutti i file nella cartella `vault/` sono normali file `.md` con frontmatter YAML: puoi aprirli anche direttamente in Obsidian, VS Code o qualsiasi editor Markdown.

## Scorciatoie da tastiera

- `⌘K` / `Ctrl+K` — **Cattura Rapida** (nuova nota in Inbox oppure aggiunta alla Daily Note di oggi)
- `⌘D` / `Ctrl+D` — Apri o crea la **Daily Note** di oggi
- `⌘G` / `Ctrl+G` — Apri il **Grafo Conoscenza**
- `⌘/` / `Ctrl+/` — Focus sulla **Ricerca**
- `⌘S` / `Ctrl+S` — Salva nota corrente (oltre al salvataggio automatico)
- Digita `[[` nell'editor — **Autocomplete** per collegare qualsiasi nota

## Test

```bash
ruby test/test_vault.rb
```
