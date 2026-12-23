# План рефакторинга `KhDenis/skills`

Краткий план приведения репозитория в порядок после запуска единого слоя федерации (`federation/`).

## 1. Ветки и worktrees
- Проверить и закрыть/слить либо удалить устаревшие ветки:
  - `claude/e2e-acceptance-20261017` (указывает на тот же коммит, что и `main`).
  - `claude/telegram-archive-update`.
  - `codex/archive-canonical-source`, `codex/archive-crash-export-check`, `codex/archive-install-check`, `codex/archive-media-proof`.
  - `feat/sale-dog` — решить, переносить ли в `skills/` или в приватный overlay.
- Выполнить `git worktree prune` и убрать 4 prunable-записи (`agent/skills-worktrees/*`) и завершённые worktrees в `wt/*`.
- Зафиксировать единственную рабочую ветку `main` (+ короткоживущие feature/PR-ветки).

## 2. Граница `public engine` vs `private overlay`
- Принять решение владельца:
  - **Вариант A (текущий):** оставить `KhDenis/skills` публичным универсальным движком (`federation/`, `telegram-archive-research/`, общие шаблоны) без IP, доменов, email, Telegram-хэндлов, Drive ID и личных данных; всё доменное и коммерческое держать строго в приватном overlay (`KhDenis/godecor/empire/`).
  - **Вариант B:** перевести `KhDenis/skills` в `private`, если появятся общие инструменты с внутренней топологией.
- Добавить лёгкую CI-проверку (secret/PII regex lint) на отсутствие хардкодов домашних путей и приватных идентификаторов в `federation/` и `telegram-archive-research/`.

## 3. Стандартизация структуры скиллов и движков
- Привести все переносимые скиллы к единой схеме `skills/e-<ветка>-<действие>/`:
  - Обязательный `SKILL.md` с точным YAML frontmatter `name: e-<ветка>-<действие>`.
  - Долгоживущая логика — в автономных CLI/скриптах (`Product != Skill`), а не в промптах.
- Для `telegram-archive-research`:
  - Выравнять `module.json`, `install.sh` и тесты с канонической версией на основном сервере.
  - Проверить единую схему `install` / `doctor` / `status` / `resume` и убрать дубли старых версий.
- Убрать устаревшие упоминания `CLAUDE.md` и выровнять `README.md` / `ROADMAP.md` под `main`.

## 4. Критерий готовности рефакторинга
- `git worktree list` показывает только актуальный рабочий каталог.
- `git branch -a` содержит `main` и только активные PR-ветки.
- `bash -n federation/bin/*.sh` и `federation/bin/doctor.sh` проходят без ошибок на macOS и Linux.
- В публичном репозитории нет IP-адресов, доменов, email, хэндлов, ID дисков и хардкодов путей пользователя.
