# AI Coding Model Benchmark

A benchmark framework for evaluating AI coding models on real-world repository analysis tasks. This project tests multiple AI models (both local via Ollama and remote via API) on their ability to review, analyze, and provide insights on codebases.

## Overview

This benchmark runs standardized code review prompts against various AI models and records their responses for comparison. It's designed to evaluate models on practical software engineering tasks like architecture analysis, bug detection, and code quality assessment.

## Prerequisites

### 1. Install Ollama (for local models)

```bash
brew install ollama
brew services start ollama
ollama --version
```

Verify installation:

```bash
ollama list
```

### 2. Install Recommended Models for M1 16GB

**General purpose model:**

```bash
ollama pull llama3.1:8b
```

**Code-specialized models:**

```bash
ollama pull qwen2.5-coder:7b
ollama pull qwen2.5:7b
ollama pull mistral:7b
```

## Running the Benchmark

### Basic Usage

```bash
pwsh ./run-model-review.ps1 -RepoPath ~/src/MyRepo -OutDir ./runs
```

### With Repository Structure Analysis

```bash
pwsh ./run-model-review.ps1 -RepoPath ~/src/MyRepo -OutDir ./runs `
  -IncludeStructure -MaxStructureChars 12000 -MaxStructureLines 800
```

### Example (MudBlazor Repository)

```bash
pwsh ./run-model-review.ps1 -RepoPath ~/code/MudBlazor -OutDir ./Runs_MudBlazor_2026_02_07 -PerRunTimeoutSec 1800
```

Or using the shell script:

```bash
./run.sh
```

## Understanding Results

Results are saved in the output directory with filenames indicating:
- Model source (ollama or codex)
- Model name
- Timestamp

Example: `ollama__qwen2.5-coder:7b__20260207-205357.md`

## Performance Considerations for M1 16GB

- Keep context window moderate (4k–8k tokens)
- Don't try to feed entire repositories at once
- For deterministic results, request concise, structured responses
- Lower creativity/temperature settings for code tasks

## Benchmarking Strategy

The benchmark evaluates models on:
1. Repository comprehension
2. Architecture analysis
3. Bug detection
4. Code quality assessment
5. Refactoring suggestions

Each model receives identical prompts to ensure fair comparison.