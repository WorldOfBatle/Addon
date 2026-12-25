# -*- coding: utf-8 -*-
r"""Патч Economist 4.7.1 -> 4.7.2 (v2): память о «застрявших» диапазонах аукциона с готовым списком.

Запуск из папки репозитория Addon:
    python patch_economist_4_7_2.py
или с путём:
    python patch_economist_4_7_2.py ArcheRageEconomist\economist.lua

Скрипт ничего не делает, если хотя бы один якорь не найден ровно один раз.
Перед правкой создаётся копия economist.lua.bak-4.7.1 рядом с файлом.
"""
import os, shutil, sys

path = sys.argv[1] if len(sys.argv) > 1 else os.path.join("ArcheRageEconomist", "economist.lua")
raw = open(path, "rb").read()
text = raw.decode("utf-8")
if "stuckKnown" in text or "'4.7.2'" in text:
    sys.exit("ОШИБКА: файл уже содержит патч 4.7.2. Верните копию economist.lua.bak-4.7.1 на место economist.lua, удалите .bak-4.7.1 и запустите заново.")
nl = "\r\n" if "\r\n" in text else "\n"

SEED_LABELS = ['Приправы / ур. 0–55', 'Приправы / ур. 56–125', 'Масла / ур. 0–55', 'Масла / ур. 56–125', 'Мебель / ур. 2–55', 'Мебель / ур. 0–1 / кач. 13', 'Мебель / ур. 0–1 / кач. 12', 'Мебель / ур. 0–1 / кач. 11', 'Мебель / ур. 0–1 / кач. 10', 'Мебель / ур. 0–1 / кач. 9', 'Мебель / ур. 0–1 / кач. 8', 'Мебель / ур. 0–1 / кач. 7', 'Мебель / ур. 0–1 / кач. 2', 'Ремесленные материалы / ур. 56–125', 'Ремесленные материалы / ур. 2–55', 'Ремесленные материалы / ур. 0–1 / кач. 13', 'Ремесленные материалы / ур. 0–1 / кач. 12', 'Ремесленные материалы / ур. 0–1 / кач. 11', 'Ремесленные материалы / ур. 0–1 / кач. 10', 'Ремесленные материалы / ур. 0–1 / кач. 9', 'Ремесленные материалы / ур. 0–1 / кач. 8', 'Ремесленные материалы / ур. 0–1 / кач. 2', 'Стекло / ур. 0–55', 'Стекло / ур. 56–125', 'Детали / ур. 0–55', 'Детали / ур. 56–125', 'Проверка · Золотой соверен', 'Приправы', 'Масла', 'Стекло', 'Детали']

def lua_str(v):
    return "'" + v.replace("\\", "\\\\").replace("'", "\\'") + "'"

SEED_LINES = ["local STUCK_SEED={"] + ["  [%s]=1," % lua_str(v) for v in SEED_LABELS] + ["}"]

def lines(*parts):
    return nl.join(parts)

PATCHES = [
    ("версия",
     "local VERSION, KEY = '4.7.1', 'AE_market_pages_v2'",
     "local VERSION, KEY = '4.7.2', 'AE_market_pages_v2'"),

    ("память застрявших диапазонов: функция",
     "local function queueCatalogRetry(s,t,soft)",
     lines(
         "-- 4.7.2: диапазоны, которые в прошлых обходах возвращали пустую страницу при счётчике 50,",
         "-- проверяются один раз без повторов. Каждый 4-й подряд обход проверяет их как раньше.",
         "local STUCK_SHORTCUT=true -- false отключает пропуск повторов",
         *SEED_LINES,
         "local function stuckKnown(label)",
         " if not STUCK_SHORTCUT or not label then return false end",
         " local d=getDB()",
         " if type(d.stuck472)~='table' then",
         "  d.stuck472={}",
         "  for k,v in pairs(STUCK_SEED) do d.stuck472[k]=v end",
         " end",
         " local c=d.stuck472[label]",
         " return c~=nil and c>=1 and c%4~=0",
         "end",
         "local function queueCatalogRetry(s,t,soft)")),

    ("не повторять точный поиск по каталогу для известных диапазонов",
     "if not t.category or s.focus or s.verifySet or t.catalogQueued471 then return false end",
     "if not t.category or s.focus or s.verifySet or t.catalogQueued471 or (not soft and stuckKnown(t.label)) then return false end"),

    ("отметка проблемного диапазона",
     "local t=table.remove(s.ranges)",
     lines(
         "local t=table.remove(s.ranges)",
         " if problem and t.label and not t.catalogRetry471 and not s.verifySet then",
         "  s.problem472=s.problem472 or {};s.problem472[t.label]=true",
         " end")),

    ("без второго прохода для известных диапазонов",
     "elseif problem and not t.secondPass and not s.verifySet then",
     "elseif problem and not t.secondPass and not s.verifySet and not stuckKnown(t.label) then"),

    ("снять отметку при успешном завершении",
     "elseif not s.verifySet then s.completed=s.completed+1 end",
     "elseif not s.verifySet then s.completed=s.completed+1;if t.label and s.problem472 then s.problem472[t.label]=nil end end"),

    ("одна попытка для известных диапазонов",
     "if s.attempts>=(s.verifySet and 3 or 2) then nextRange(s,reason)",
     "if s.attempts>=(s.verifySet and 3 or 2) or (stuckKnown((s.ranges[#s.ranges] or {}).label) and tostring(reason):find('пустая страница',1,true)) then nextRange(s,reason)"),

    ("сохранение счётчиков после полного обхода",
     "d.timing471={time=now,lines=timings}",
     lines(
         "d.timing471={time=now,lines=timings}",
         " if s.finished and not s.focus and not s.verifySet then",
         "  local oldStuck,newStuck=d.stuck472 or {},{}",
         "  for label in pairs(s.problem472 or {}) do newStuck[label]=(oldStuck[label] or 0)+1 end",
         "  d.stuck472=newStuck",
         " end")),

    ("строка STUCK472 в отчёт",
     "lines[#lines+1]='RECOVERY44 extraNames='..(s.recovery44 or 0)..' split='..(s.splits44 or 0)..' softEnds='..(s.softEnds or 0)",
     lines(
         "lines[#lines+1]='RECOVERY44 extraNames='..(s.recovery44 or 0)..' split='..(s.splits44 or 0)..' softEnds='..(s.softEnds or 0)",
         " local stuckRanges472=0",
         " for _,c in pairs(d.stuck472 or {}) do if c>=1 then stuckRanges472=stuckRanges472+1 end end",
         " lines[#lines+1]='STUCK472 knownRanges='..stuckRanges472")),
]

for name, old, new in PATCHES:
    n = text.count(old)
    if n != 1:
        sys.exit("ОШИБКА: якорь «%s» найден %d раз (нужен ровно 1). Файл не изменён." % (name, n))

backup = path + ".bak-4.7.1"
if os.path.exists(backup):
    sys.exit("ОШИБКА: %s уже существует. Переименуйте или удалите её и запустите заново." % backup)
shutil.copyfile(path, backup)

for name, old, new in PATCHES:
    text = text.replace(old, new, 1)

open(path, "wb").write(text.encode("utf-8"))

notes = os.path.join(os.path.dirname(path) or ".", "ArcheRage_Addon_Changes.txt")
head = ("ArcheRage Economist 4.7.2\r\n\r\n"
        "- Память о диапазонах аукциона, которые возвращали пустую страницу при счётчике 50 в обходах 21.12 и 24.12: такой диапазон проверяется один раз без повторов, каждый 4-й подряд обход проверяется полностью. Список этих диапазонов задан заранее (STUCK_SEED), поэтому ускорение работает с первого обхода.\r\n"
        "- Для таких диапазонов не запускается точный поиск по каталогу. В отчёт добавлена строка STUCK472.\r\n"
        "- Константа STUCK_SHORTCUT=false возвращает прежнее поведение.\r\n"
        "Статус: изменено в коде; не проверено в клиенте.\r\n\r\n")
if os.path.exists(notes):
    old_notes = open(notes, "rb").read().decode("utf-8")
    open(notes, "wb").write((head + old_notes).encode("utf-8"))

print("Готово: применено %d правок. Копия: %s" % (len(PATCHES), backup))
