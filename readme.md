# 1. Установить Ollama (CLI)

```bash
brew install ollama
brew services start ollama
ollama --version
```

Проверка:

```bash
ollama list
```

## 2. Поставить 2 модели под M1 16GB

**База (универсальная, быстрая):**

```bash
ollama pull llama3.1:8b
```

**Кодовая (для генерации/рефакторинга кода):**

```bash
ollama pull qwen2.5-coder:7b
```

**Запуск:**

```bash
ollama run llama3.1:8b
# или
ollama run qwen2.5-coder:7b
```

## 3. Быстрый "бенч под себя" (10 задач)

Сохраните файл `bench.md` и прогоняйте одинаковые запросы на обеих моделях:

```bash
cat > bench.md <<'EOF'
Задача: Ты помощник разработчика. Отвечай кратко и по делу.
1) Объясни этот код и укажи потенциальные баги.
2) Предложи план рефакторинга.
3) Напиши тесты (xUnit).
4) Найди узкие места по производительности.
EOF
```

Запуск с подачей файла:

```bash
ollama run qwen2.5-coder:7b < bench.md
```

## 4. Анализ большого репозитория через "ручной RAG" в CLI (без плагинов)

Идея: не скармливать всё, а давать структуру → модель выбирает файлы → вы подаёте выбранные файлы.

### Шаг A: дать структуру репо

```bash
cd /path/to/repo
find . -maxdepth 4 -type f \
  -not -path '*/bin/*' -not -path '*/obj/*' -not -path '*/.git/*' \
  | sed 's|^\./||' > repo_files.txt
```

Спросить у модели, какие файлы открыть:

```bash
cat > ask_files.md <<'EOF'
У меня .NET репозиторий. Вот список файлов (до 4 уровней).
Выбери:
- 10 самых важных файлов для понимания архитектуры
- 10 файлов, где вероятны проблемы (DI, конфиг, логирование, инфраструктура)
Выведи списком путей и почему.
EOF

cat repo_files.txt ask_files.md | ollama run qwen2.5-coder:7b
```

### Шаг B: подать содержимое выбранных файлов

Вы копируете список путей из ответа в переменную и печатаете их содержимое:

```bash
FILES=(
"src/YourApp/Program.cs"
"src/YourApp/appsettings.json"
"src/YourApp/DependencyInjection.cs"
)

for f in "${FILES[@]}"; do
  echo "===== FILE: $f ====="
  sed -n '1,240p' "$f"
  echo
done | ollama run qwen2.5-coder:7b
```

Так вы избегаете переполнения контекста на M1 16GB.

## 5. Параметры, которые обычно подходят для кода на M1 16GB

- Контекст держите умеренным (4k–8k), не пытайтесь "всё репо".
- Для детерминизма: просите "коротко, списком, без воды", и низкую креативность.

Если хотите, можно сделать отдельную "модель-конфиг" под код с фиксированными параметрами через Modelfile (чтобы каждый раз не думать). Скажите, под .NET вы хотите стиль ответов: "архитектура/ADR" или "практичные патчи и тесты" — дам готовый Modelfile и команды.

## Becnchmark

```bash

pwsh ./run-model-review.ps1 -RepoPath ~/src/MyRepo -OutDir ./runs

pwsh ./run-model-review.ps1 -RepoPath ~/src/MyRepo -OutDir ./runs `
  -IncludeStructure -MaxStructureChars 12000 -MaxStructureLines 800
```

pwsh ./run-model-review.ps1 -RepoPath ~/code/MudBlazor -OutDir ./runs2026_02_07