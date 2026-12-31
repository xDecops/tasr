# How to add a language

TinyASR ships **38 packs for 75 languages**. A pack is not one language —
it bundles languages that share a subword vocabulary, and its filename lists
them: `pl-cs-sk` = Polish, Czech, Slovak; `fr-de` = French, German. You need
the pack that *contains* your language, not a pack named after it (Slovak
lives in `pl-cs-sk` — that is what the table below is for).

One pack ≈ 30–38 MB on disk and ~50 MB in RAM while transcribing.

## Way 1 — ask your agent (easiest)

Everything here is plain config + one idempotent script. In your agent
session, say:

> add German to TinyASR

Your agent will run `./install.sh --langs de` (or the manual steps below)
and update `~/.config/tinyasr/config.toml`. No special tooling required.

## Way 2 — the installer

```bash
./install.sh --langs de,en        # downloads the needed packs and ADDS them
                                  # to your packs list (existing languages are
                                  # kept — to remove one, edit packs in config.toml)
./install.sh --langs sk,cs,pl     # more languages at once
```

Already-installed packs are skipped; only new ones download.

## Way 3 — manual

```bash
# 1. download the pack that contains your language (see table)
curl -fL -o fr-de.tzf.gz \
  https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/fr-de.tzf.gz

# 2. place + decompress it
mv fr-de.tzf.gz ~/.local/share/tinyasr/models/
gunzip -kc ~/.local/share/tinyasr/models/fr-de.tzf.gz \
  > ~/.local/share/tinyasr/models/fr-de.tzf

# 3. tell the config it exists (add the code to the packs list)
$EDITOR ~/.config/tinyasr/config.toml     # packs = ["en", "de"]
```

If you use a fixed `language = "de"`, you are done. With
`language = "auto"`, detection already covers `de` — `tinylid` candidates are
built from every installed pack automatically.

## Language → pack table

| Language | Code | Pack |
|---|---|---|
| English, Spanish, Italian, Portuguese | en es it pt | `en-es-it-pt` |
| Polish, Czech, **Slovak** | pl cs sk | `pl-cs-sk` |
| French, German | fr de | `fr-de` |
| English, Russian, Ukrainian | en ru uk | `en-ru-uk` |
| English, Persian | en fa | `en-fa` |
| English, Khmer | en km | `en-km` |
| Persian | fa | `fa` |
| Dutch, Swedish, Norwegian, Danish, Icelandic, Afrikaans | nl sv no da is af | `nl-sv-no-da-is-af` |
| Bulgarian, Serbian, Croatian, Bosnian, Slovenian, Macedonian | bg sr hr bs sl mk | `bg-sr-hr-bs-sl-mk` |
| Hungarian, Finnish, Estonian | hu fi et | `hu-fi-et` |
| Lithuanian, Latvian | lt lv | `lt-lv` |
| Romanian, Albanian | ro sq | `ro-sq` |
| Turkish, Azerbaijani | tr az | `tr-az` |
| Georgian, Armenian | ka hy | `ka-hy` |
| Kazakh, Kyrgyz | kk ky | `kk-ky` |
| Tamil, Telugu, Kannada, Malayalam | ta te kn ml | `ta-te-kn-ml` |
| Gujarati, Bengali, Punjabi, Sinhala, Odia, Assamese | gu bn pa si or as | `gu-bn-pa-si-or-as` |
| Hindi, Marathi, Urdu | hi mr ur | `hi-mr-ur` |
| Indonesian, Malay | id ms | `id-ms` |
| Thai, Lao | th lo | `th-lo` |
| Tatar, Bashkir | tt ba | `tt-ba` |
| Amharic | am | `am` |
| Arabic | ar | `ar` |
| Belarusian | be | `be` |
| Bengali | bn | `bn` |
| Greek | el | `el` |
| Hebrew | he | `he` |
| Japanese | ja | `ja` |
| Korean | ko | `ko` |
| Kurdish | ku | `ku` |
| Mongolian | mn | `mn` |
| Burmese | my | `my` |
| Tajik | tg | `tg` |
| Turkmen | tk | `tk` |
| Uzbek | uz | `uz` |
| Vietnamese | vi | `vi` |
| Cantonese | yue | `yue` |
| Chinese (Mandarin) | zh | `zh` |

Bengali appears twice on purpose: the dedicated `bn` pack beats `gu-bn-pa-si-or-as`
if you only want Bengali; the big South-Asian pack saves downloads if you want
several of them.

Full list of packs (any not in the table above):
[`models/` on Hugging Face](https://huggingface.co/TelegramMessenger/TinyASR/tree/main/models).

## Planned: `tinyasr-lang`

A dedicated lifecycle command is planned with the plugin release:

```bash
tinyasr-lang list        # all 75 languages: installed ✓ / missing (size)
tinyasr-lang add de      # resolves the pack, downloads, updates config
tinyasr-lang remove de
```

Until then, Ways 1–3 above are equivalent — same code path, same config.
