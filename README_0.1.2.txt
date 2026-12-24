ArcheRage Economist v0.1.2

Install: close game, extract archive into Documents\ArcheRage\Addon (overwrite economist.lua and toc.g).
Open auction manually, search a single item, open addon via Esc and click AE: сохранить страницу once.
Chat output contains raw buyout price, both stack fields and a conditional unit price (only if raw price is total). Compare multi-item rows with the auction UI. No automatic queries, purchases or sales.
History stores up to 450 lot observations using ADDON:SaveData under key AE_market_pages_v2. Repeated manual captures are separate observations. The physical storage file is not known yet. History button prints last ten rows in chat; not a CSV file. Persistence requires in-client testing.
Single-lot raw value 35000 = 3.5000 gold confirmed from screenshots. Multi-item semantics not yet confirmed. No full-market min/average calculated; single-item-lot minimum is scoped to the current page and grade.
