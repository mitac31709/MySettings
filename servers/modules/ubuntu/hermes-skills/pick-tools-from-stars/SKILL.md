---
name: pick-tools-from-stars
description: >-
  Use this when choosing a tool, library, framework, CLI, MCP server, or agent
  skill for a task: first look in the user's own GitHub stars and in official
  vendor skill catalogs, then recommend well-known, actively maintained options
  with reasons.
---
# Pick tools from GitHub stars and official skill catalogs

Goal: when a task needs a tool, library, CLI, MCP server, or agent skill, prefer things the user already trusts (their GitHub stars) and official vendor catalogs over random web results, while still checking quality.

## 1. Clarify the need
Write down in one line what the tool must do, plus hard constraints (language/runtime, OS, hardware such as GPU/VRAM, license, offline/local, budget). Use what you already know about the user's environment.

## 2. Search the user's GitHub stars
- Find the user's GitHub login (ask once if unknown, or use `gh api user --jq .login` when `gh` is logged in as them).
- Use a local cache if one exists (e.g. a stars CSV/JSON the user keeps); otherwise fetch live, read-only:
  `gh api --paginate "users/<login>/starred?per_page=100" --jq '.[] | [.full_name,.html_url,.description,.language,(.topics|join(" ")),.stargazers_count,.pushed_at,.archived] | @tsv'`
  (or the unauthenticated REST API `https://api.github.com/users/<login>/starred` if `gh` is unavailable).
- If the user organizes stars into GitHub star lists, use the list names as a category hint.
- Match on description, topics, name, and language with several synonyms (including other languages the user writes in). Skim the README of plausible hits before recommending.

## 3. Search official skill / plugin catalogs (when an agent skill or plugin would help)
- Run `npx -y skills find "<query>"`, optionally narrowed with `--owner <publisher>` to official publishers, e.g. anthropics, openai, cursor, github, google, google-gemini, microsoft, vercel-labs, cloudflare, huggingface, awslabs.
- Also consider the vendors' official repos directly (e.g. anthropics/skills, anthropics/claude-plugins-official, openai/skills, openai/plugins, cursor/plugins, github/awesome-copilot, google/skills, vercel-labs/agent-skills, huggingface/skills, microsoft/skills, cloudflare/skills). Verify a repo is owned by the vendor's org before calling it official.

## 4. Quality filter (apply to every candidate)
- Check `gh api repos/<owner>/<repo>`: stars, `pushed_at`, `archived`, license.
- Prefer well-known, actively maintained projects. Drop archived repos, ones with no meaningful activity in ~1 year, and ones with very few stars, unless nothing better exists (then say so).
- Stars can include old or joke repos: being starred is a signal of interest, not of quality.
- If nothing in the stars or official catalogs fits, say so and fall back to a normal search for the established standard tool. Never force a starred repo.

## 5. Recommend
- Give 1 top pick plus up to 2-3 alternatives. For each: name with link, one line on what it does, why it fits this task and constraints, stars and last update, and whether it came from the user's stars, an official catalog, or general search.
- Don't invent stars, dates, or features; only report what you verified.
- Installing, starring, or changing anything requires the user's go-ahead; this skill is read-only by default.
