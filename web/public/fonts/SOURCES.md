# Shipped fonts

Each directory holds one family from its upstream release, with that release's
licence as `OFL.txt` (SIL Open Font License 1.1).
`web/src/lib/ui/foundation/fonts.css` declares their faces and
`web/src/lib/ui/foundation/fonts.ts` lists them for the font picker. File names
carry the upstream version: `albedo web` serves every release with the same
modification time, so a changed file needs a new name.

| Family                     | Source                                                                                    | Files                                     |
| -------------------------- | ----------------------------------------------------------------------------------------- | ----------------------------------------- |
| Inter                      | rsms/inter release v4.1, `InterVariable.ttf`, `InterVariable-Italic.ttf`                  | opsz pinned to 14, subset                 |
| Hanken Grotesk             | marcologous/hanken-grotesk @ eff37d1, `fonts/variable/*[wght].ttf`                        | subset                                    |
| IBM Plex Sans              | IBM/plex release @ibm/plex-sans-variable@0.2.0, `fonts/split/woff2`                       | IBM's Latin1/2/3 and Pi files, unmodified |
| Atkinson Hyperlegible Next | googlefonts/atkinson-hyperlegible-next @ 7925f50, `fonts/variable/*[wght].ttf`            | subset                                    |
| Geist                      | vercel/geist-font release v1.10.0 (font version 1.900), `Geist/variable`                  | subset                                    |
| Paper Mono                 | paper-design/paper-mono release v1.000, `fonts/variable/PaperMono[wght].ttf`              | subset                                    |
| JetBrains Mono             | JetBrains/JetBrainsMono release v2.304, `fonts/variable`                                  | subset                                    |
| IBM Plex Mono              | IBM/plex release @ibm/plex-mono-variable@1.0.0, `fonts/split/woff2`                       | IBM's Latin1/2/3 and Pi files, unmodified |
| Commit Mono                | eigilnikolajsen/commit-mono @ d407cd2, `src/fonts/fontlab/CommitMonoV143-VF.ttf` (v1.143) | ital axis split into two files, subset    |
| Geist Mono                 | vercel/geist-font release v1.10.0 (font version 1.900), `GeistMono/variable`              | subset                                    |

IBM Plex reserves the font name "Plex", so its files ship as IBM built them; the
others are subset with fontTools 4.63:

```
pyftsubset <file> --flavor=woff2 --layout-features='*' \
  --name-IDs=0,1,2,3,4,5,6,13,14 --name-languages='*' --notdef-outline \
  --unicodes=U+0000-00FF,U+0131,U+0152-0153,U+02BB-02BC,U+02C6,U+02DA,U+02DC,U+0304,U+0308,U+0329,U+2000-206F,U+20AC,U+2122,U+2191,U+2193,U+2212,U+2215,U+FEFF,U+FFFD,U+0100-02BA,U+02BD-02C5,U+02C7-02CC,U+02CE-02D7,U+02DD-02FF,U+0300-036F,U+1D00-1DBF,U+1E00-1E9F,U+1EF2-1EFF,U+2020,U+20A0-20C0,U+2113,U+2C60-2C7F,U+A720-A7FF,U+2070-209F,U+2100-218F,U+2190-21FF,U+2200-22FF,U+2300-23FF,U+2400-243F,U+2500-25FF,U+2600-26FF,U+2700-27BF,U+27F0-27FF,U+2800-28FF,U+2B00-2BFF,U+E0A0-E0D7,U+FB00-FB06
```

That is Google Fonts' latin and latin-ext ranges plus combining marks, super-
and subscripts, letterlike symbols, arrows, mathematical operators, technical
symbols, box drawing, block elements, geometric shapes, dingbats, braille and
the powerline range, keeping whatever of those each family draws. Inter's
optical size axis and Commit Mono's italic axis were fixed first with
`fontTools.varLib.instancer` (`opsz=14`; `ital=0` and `ital=1`).
