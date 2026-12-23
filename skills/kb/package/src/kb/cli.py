"""``kb``: index notes, search them, walk their links, extract a day of transcripts."""

from __future__ import annotations

import argparse
import json
import os
import sys
from datetime import date, timedelta
from pathlib import Path

from kb import remote as remote_kb
from kb.embed import ModelUnavailable, get_embedder
from kb.extract import extract_day
from kb.index import Index, row_media
from kb.media import examine, human_size, root_of
from kb.notes import TRUSTS, TYPES, load_notes

SYNC = Path.home() / ".claude-sync"
# In the config sync when there is one, so the notes reach every computer; else local.
DEFAULT_NOTES = (SYNC if SYNC.is_dir() else Path.home() / ".claude") / "knowledge"
# Claude Code's own memory, as the config sync stores it, reads as notes too.
MEMORY_FOLDERS = (SYNC / "memory", SYNC / "memory-repos", SYNC / "memory-folders")
DEFAULT_DB = Path.home() / ".claude" / "kb" / "index.sqlite"
DEFAULT_TRANSCRIPTS = Path.home() / ".claude" / "kb" / "transcripts"
SETTINGS = Path.home() / ".claude" / "kb" / "kb.env"


def load_settings(path: Path | None = None) -> None:
    """The KB_ settings setup wrote to kb.env, for the variables not already set.

    Without them, a ``kb search`` run outside the hooks (by Claude, by hand) loads the
    embedding model a computer set to ``KB_EMBED=none``: 40 s on a slow Windows computer.
    The file is written for bash, so on Windows a ``/c/...`` path becomes ``C:/...``.
    """
    path = path or Path(os.environ.get("KB_ENV") or SETTINGS)
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return
    for line in lines:
        key, sep, value = line.strip().partition("=")
        if not sep or not key.startswith("KB_") or key in os.environ:
            continue
        value = value.strip().strip("'\"")
        if os.name == "nt" and len(value) > 2 and value[0] == "/" and value[2:3] in ("/", ""):
            value = f"{value[1].upper()}:/{value[3:]}"
        os.environ[key] = value


def main(argv: list[str] | None = None) -> int:
    load_settings()
    parser = build_parser()
    args = parser.parse_args(argv)
    if not hasattr(args, "func"):
        parser.print_help()
        return 1
    try:
        return args.func(args) or 0
    except KeyboardInterrupt:
        return 130


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="kb", description=__doc__)
    parser.add_argument(
        "--notes",
        action="append",
        type=Path,
        help=f"notes folder, repeatable (default: $KB_NOTES or {DEFAULT_NOTES})",
    )
    parser.add_argument("--db", type=Path, help=f"index file (default: $KB_DB or {DEFAULT_DB})")
    parser.add_argument(
        "--embed", choices=["fastembed", "hash", "none"], help="embedder (default: $KB_EMBED)"
    )
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    sub = parser.add_subparsers()

    p = sub.add_parser("index", help="bring the index up to date with the notes")
    p.set_defaults(func=cmd_index)

    p = sub.add_parser("search", help="text and semantic search")
    p.add_argument("query", nargs="+")
    p.add_argument("-n", "--limit", type=int, default=8)
    p.add_argument("--type", action="append", dest="types")
    p.add_argument("--topic")
    p.add_argument("--trust", action="append")
    p.add_argument("--all", action="store_true", help="include notes no longer valid today")
    p.add_argument("--media", action="store_true", help="only notes with a picture or a video")
    p.add_argument("--on", type=date.fromisoformat, help="notes valid on that date")
    mode = p.add_mutually_exclusive_group()
    mode.add_argument(
        "--text", action="store_true", help="full text only, never loads the model (fast)"
    )
    mode.add_argument(
        "--hybrid", action="store_true", help="always add the semantic search to the text one"
    )
    p.add_argument(
        "--space",
        choices=remote_kb.SPACES,
        help="the server's notes to ask for (default and widest: $KB_REMOTE_SPACE)",
    )
    p.set_defaults(func=cmd_search)

    p = sub.add_parser("related", help="notes linked to one, through up to DEPTH links")
    p.add_argument("name")
    p.add_argument("--depth", type=int, default=2)
    p.add_argument("--mermaid", action="store_true", help="print a Mermaid mind map")
    p.set_defaults(func=cmd_related)

    p = sub.add_parser("show", help="print a note")
    p.add_argument("name", nargs="+")
    p.add_argument("--brief", action="store_true", help="front matter and the first lines only")
    p.set_defaults(func=cmd_show)

    p = sub.add_parser(
        "add", help="keep an image or a video: Claude looks at it and writes the note to find it by"
    )
    p.add_argument("files", nargs="+", type=Path, metavar="FILE")
    p.add_argument("--text", default="", help="what you say of it: first in the note")
    p.add_argument("--title", help="the note's title; with --text too, Claude is not asked")
    p.add_argument("--name", help="the note's name (default: from its title)")
    p.add_argument("--to", metavar="NOTE", help="add it to this note instead of a new one")
    p.add_argument("--topic", action="append", dest="topics")
    p.add_argument("--type", choices=TYPES)
    p.add_argument("--trust", choices=TRUSTS)
    p.add_argument("--model", help="Claude model (default: $KB_CURATE_MODEL or sonnet)")
    p.set_defaults(func=cmd_add)

    p = sub.add_parser("check", help="report malformed notes and dangling links")
    p.set_defaults(func=cmd_check)

    p = sub.add_parser(
        "lint", help="what to tidy: orphans, stale projects, near-duplicates, broken links"
    )
    p.add_argument("--stale-days", type=int, help="days without a date before a project is stale")
    p.set_defaults(func=cmd_lint)

    p = sub.add_parser("link", help="link the notes that read alike (in the first notes folder)")
    p.add_argument("--apply", action="store_true", help="write the links and a report")
    p.add_argument("--min", type=float, help="similarity needed (default: $KB_LINK_MIN or 0.6)")
    p.add_argument("--per-note", type=int, help="new links per note and run at most (default: 3)")
    p.set_defaults(func=cmd_link)

    p = sub.add_parser("site", help="the whole base as one HTML page: graph, hubs, health")
    p.add_argument("--out", type=Path, help="the page (default: site.html next to the index)")
    p.add_argument("--open", action="store_true", help="open it in the browser")
    p.set_defaults(func=cmd_site)

    p = sub.add_parser(
        "graph", help="every note's place on a 3D map, its links and groups (as kb serve's /graph)"
    )
    p.set_defaults(func=cmd_graph)

    p = sub.add_parser("stats", help="what the index holds")
    p.set_defaults(func=cmd_stats)

    p = sub.add_parser("extract", help="reduce a day of Claude Code transcripts to Markdown")
    p.add_argument("--day", type=date.fromisoformat, help="YYYY-MM-DD (default: yesterday)")
    p.add_argument("--projects", type=Path, help="Claude Code projects folder")
    p.add_argument("--out", type=Path, help="output folder (default: ~/.claude/kb/transcripts)")
    p.set_defaults(func=cmd_extract)

    p = sub.add_parser("curate", help="have Claude turn a day of transcripts into notes")
    p.add_argument("--day", type=date.fromisoformat, help="YYYY-MM-DD (default: yesterday)")
    p.add_argument(
        "--transcripts", type=Path, help="extract output (default: ~/.claude/kb/transcripts)"
    )
    p.add_argument("--projects", type=Path, help="Claude Code projects folder")
    p.add_argument(
        "--model",
        help="Claude model (default: $KB_CURATE_MODEL or sonnet); $KB_CURATE_ENGINE picks "
        "the subscription (claude -p, the default) or the API",
    )
    p.add_argument(
        "--max-new", type=int, help="new notes per day at most (default: $KB_CURATE_MAX or 15)"
    )
    p.add_argument(
        "--material",
        type=Path,
        help="curate this Markdown file instead: what another agent wrote about its own work",
    )
    p.add_argument("--name", help="who wrote the material (default: the file's name)")
    p.set_defaults(func=cmd_curate)

    p = sub.add_parser("serve", help="serve the index over HTTP (token in $KB_TOKEN)")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8800)
    p.add_argument(
        "--repo-dir",
        type=Path,
        help="git clone of the notes, pulled before each refresh; cloned from $KB_REPO"
        " (owner/repo or URL, with $KB_GITHUB_TOKEN) when missing",
    )
    p.add_argument(
        "--pull-every",
        type=float,
        help="seconds between refreshes, 0 for none (default: $KB_PULL_SECONDS or 300)",
    )
    p.set_defaults(func=cmd_serve)
    return parser


def notes_roots(args: argparse.Namespace) -> list[Path]:
    if args.notes:
        return args.notes
    env = os.environ.get("KB_NOTES")
    if env:
        return [Path(p) for p in env.split(os.pathsep) if p]
    return [DEFAULT_NOTES, *MEMORY_FOLDERS]


def open_index(args: argparse.Namespace, with_embedder: bool = True) -> Index:
    db = args.db or Path(os.environ.get("KB_DB") or DEFAULT_DB)
    embedder = get_embedder(args.embed) if with_embedder else None
    return Index(db, embedder)


def emit(args: argparse.Namespace, data: object, text: str) -> None:
    print(json.dumps(data, ensure_ascii=False, indent=2, default=str) if args.json else text)


def cmd_index(args: argparse.Namespace) -> int:
    roots = [r for r in notes_roots(args) if r.exists()]
    if not roots:
        print("No notes folder found: " + ", ".join(str(r) for r in notes_roots(args)))
        return 1
    notes = load_notes(roots)
    index = open_index(args)
    stats = index.update(notes, roots)
    emit(
        args,
        stats.__dict__,
        f"{len(notes)} notes: {stats.added} added, {stats.changed} changed,"
        f" {stats.removed} removed, {stats.unchanged} unchanged;"
        f" {stats.chunks_embedded} chunks embedded",
    )
    return 0


def remote_settings() -> remote_kb.Remote | None:
    try:
        return remote_kb.from_env()
    except ValueError as exc:
        print(f"kb: {exc}; the server is not asked.", file=sys.stderr)
        return None


def search_server(
    server: remote_kb.Remote, args: argparse.Namespace, query: str, mode: str
) -> list[dict] | None:
    """The server's hits, or None after saying on stderr why it gave none."""
    try:
        return server.search(query, args.limit, args.types, args.all, mode, args.space)
    except remote_kb.RemoteError as exc:
        print(f"kb: the server did not answer ({exc}); full-text search here.", file=sys.stderr)
        return None


def emit_server_hits(args: argparse.Namespace, hits: list[dict]) -> int:
    lines = []
    for hit in hits:
        lines.append(f"{hit['name']}  [{hit['type']}]  {hit['title']}")
        lines.append(f"    {hit['snippet']}")
        where = ", ".join(x for x in (hit["space"], "expired" if hit["expired"] else "") if x)
        lines.append(f"    from the server ({where})" if where else "    from the server")
    emit(args, hits, "\n".join(lines) or "No match (from the server).")
    return 0 if hits else 1


def cmd_search(args: argparse.Namespace) -> int:
    server = remote_settings()
    if server and args.space and not server.allows(args.space):
        print(
            f"kb: --space {args.space} asks more than KB_REMOTE_SPACE={server.space} allows.",
            file=sys.stderr,
        )
        return 2
    # The server has no topic, trust, date or media filter: with one, the search stays here.
    if args.topic or args.trust or args.on or args.media:
        server = None
    index = open_index(args)
    query = " ".join(args.query)
    mode = "text" if args.text else "hybrid" if args.hybrid else "auto"
    local_empty = index.conn.execute("SELECT 1 FROM notes LIMIT 1").fetchone() is None
    if server and server.wanted(local_empty, mode, args.embed):
        hits = search_server(server, args, query, mode)
        if hits is not None:
            return emit_server_hits(args, hits)
        server, mode = None, "text"
    valid_on = None if args.all else (args.on or date.today())

    def local(mode: str) -> list:
        return index.search(
            query,
            limit=args.limit,
            types=args.types,
            topic=args.topic,
            valid_on=valid_on,
            trust=args.trust,
            mode=mode,
            media=args.media,
        )

    try:
        hits = local(mode)
    except ModelUnavailable as exc:
        if server:
            remote_hits = search_server(server, args, query, mode)
            if remote_hits is not None:
                return emit_server_hits(args, remote_hits)
        else:
            print(
                f"kb: the semantic model did not load ({exc}); full-text search.", file=sys.stderr
            )
        hits = local("text")
    lines = []
    for hit in hits:
        tag = f"{hit.type}" + (f", {hit.trust}" if hit.trust != "agent" else "")
        lines.append(f"{hit.name}  [{tag}]  {hit.title}")
        lines.append(f"    {hit.snippet}")
        lines.append(f"    {hit.path}")
        lines += media_lines(hit.media, "    ")
    emit(args, [h.as_dict() for h in hits], "\n".join(lines) or "No match.")
    return 0 if hits else 1


def cmd_related(args: argparse.Namespace) -> int:
    from kb.graph import related

    nodes, edges = related(open_index(args, with_embedder=False), args.name, args.depth)
    if args.mermaid:
        lines = ["mindmap", f"  root(({args.name}))"]
        children: dict[str, list[str]] = {}
        for src, dst in edges:
            children.setdefault(src, []).append(dst)
            children.setdefault(dst, []).append(src)
        placed = {args.name.lower()}

        def walk(name: str, indent: int) -> None:
            for child in sorted(children.get(name, [])):
                if child in placed:
                    continue
                placed.add(child)
                lines.append("  " * indent + child)
                walk(child, indent + 1)

        walk(args.name.lower(), 2)
        emit(args, {"nodes": nodes, "edges": edges}, "\n".join(lines))
        return 0
    lines = []
    for node in nodes:
        if node["via"] != "link":
            continue
        marker = "?" if node["type"] == "missing" else node["type"]
        lines.append(f"{'  ' * node['depth']}{node['name']}  [{marker}]  {node['title']}")
    for heading, prefix in (("Same topics:", "topic"), ("Reads like:", "reads like")):
        found = [n for n in nodes if n["via"].startswith(prefix)]
        if found:
            lines += ["", heading]
            lines += [f"  {n['name']}  [{n['type']}, {n['via']}]  {n['title']}" for n in found]
    emit(args, {"nodes": nodes, "edges": edges}, "\n".join(lines) or "Unknown note.")
    return 0


BRIEF_CHARS = 600


def media_lines(media: list[dict], indent: str = "") -> list[str]:
    """One line per picture with where it is, for whoever wants to open it."""
    return [f"{indent}{m['kind']}: {m['path']} ({human_size(m['bytes'])})" for m in media]


def show_server_note(note: dict, brief: bool) -> None:
    def field(key: str) -> str:
        value = note.get(key)
        return " ".join(value.split()) if isinstance(value, str) else ""

    name, title = field("id"), field("title")
    kind, trust = field("type") or "fact", field("trust") or "agent"
    topics = [t for t in note.get("topics") or [] if isinstance(t, str)]
    held = note.get("media") if isinstance(note.get("media"), list) else []
    seen = f"media: {len(held)} on the server, shown in its app" if held else ""
    if brief:
        body = " ".join(note["body"].split())
        if len(body) > BRIEF_CHARS:
            body = body[:BRIEF_CHARS].rstrip() + " […]"
        print(f"# {name}  [{kind}, {trust}]  {title}  (from the server)")
        if topics:
            print(f"topics: {', '.join(topics)}")
        if seen:
            print(seen)
        print(body)
        print()
        return
    lines = ["(from the server)", "---", f"name: {name}", f"title: {title}", f"type: {kind}"]
    lines.append(f"trust: {trust}")
    for key in ("source", "created", "valid_from", "valid_until", "space"):
        if field(key):
            lines.append(f"{key}: {field(key)}")
    if topics:
        lines.append(f"topics: [{', '.join(topics)}]")
    if seen:
        lines.append(seen)
    lines += ["---", "", note["body"].rstrip()]
    if note.get("truncated") is True:
        lines.append("[…]")
    print("\n".join(lines))


def cmd_show(args: argparse.Namespace) -> int:
    index = open_index(args, with_embedder=False)
    server = remote_settings()
    missing = 0
    for name in args.name:
        row = index.get(name)
        if row is None and server:
            try:
                note = server.note(name)
            except remote_kb.RemoteError as exc:
                print(f"kb: the server did not answer ({exc}).", file=sys.stderr)
                note = None
            if note is not None:
                show_server_note(note, args.brief)
                continue
        if row is None:
            print(f"Unknown note: {name}")
            missing += 1
            continue
        if args.brief:
            body = " ".join(row["body"].split())
            if len(body) > BRIEF_CHARS:
                body = body[:BRIEF_CHARS].rstrip() + " […]"
            topics = ", ".join(json.loads(row["topics"]))
            print(f"# {row['name']}  [{row['type']}, {row['trust']}]  {row['title']}")
            if topics:
                print(f"topics: {topics}")
            print("\n".join([*media_lines(row_media(row)), body]))
            print()
            continue
        path = Path(row["path"])
        print(path.read_text(encoding="utf-8") if path.exists() else row["body"])
        held = media_lines(row_media(row))
        if held:
            print("\n".join(["Files of this note (open them to see them):", *held]) + "\n")
    return 1 if missing else 0


def cmd_add(args: argparse.Namespace) -> int:
    """Files kept with a note each, then searchable at once by their words (the next
    ``kb index`` adds the semantic search)."""
    from kb.curate import DEFAULT_MODEL, runner_from_env
    from kb.look import add

    if len(args.files) > 1 and (args.title or args.name):
        print("kb add: --title and --name are for one file at a time.", file=sys.stderr)
        return 2
    roots = notes_roots(args)
    roots[0].mkdir(parents=True, exist_ok=True)
    fixed = {k: getattr(args, k) for k in ("title", "name", "to", "topics", "type", "trust")}
    model = args.model or os.environ.get("KB_CURATE_MODEL") or DEFAULT_MODEL
    files = [f.expanduser() for f in args.files]
    try:
        report = add(
            files,
            roots[0],
            lambda: runner_from_env(model),
            date.today(),
            readonly_roots=[r for r in roots[1:] if r.is_dir()],
            fixed=fixed,
            words=" ".join(args.text.split()),
        )
    except ValueError as exc:
        print(f"kb add: {exc}", file=sys.stderr)
        return 2
    present = [r for r in roots if r.exists()]
    if report.created or report.merged:
        open_index(args, with_embedder=False).update(load_notes(present), present)
    lines = [f"kept, new note {line}" for line in report.created]
    lines += [f"kept, added to {line}" for line in report.merged]
    lines += [f"not kept: {line}" for line in [*report.dropped, *report.errors]]
    if report.errors:
        lines.append("With --title and --text, a file is kept without asking Claude.")
    data = {k: getattr(report, k) for k in ("created", "merged", "dropped", "errors")}
    emit(args, data, "\n".join(lines))
    return 1 if report.errors or not (report.created or report.merged) else 0


def cmd_check(args: argparse.Namespace) -> int:
    roots = [r for r in notes_roots(args) if r.exists()]
    notes = load_notes(roots)
    names = {n.name for n in notes}
    report = []
    for note in notes:
        problems = note.problems()
        problems += [f"link to unknown note {link!r}" for link in note.links if link not in names]
        root = root_of(note.path, roots)
        if note.media and root is not None:
            problems += examine(note.media, note.path, root)[1]
        for problem in problems:
            report.append({"path": str(note.path), "problem": problem})
    seen: dict[str, Path] = {}
    for note in notes:
        if note.name in seen and note.path is not None:
            report.append(
                {"path": str(note.path), "problem": f"name {note.name!r} also in {seen[note.name]}"}
            )
        elif note.path is not None:
            seen[note.name] = note.path
    emit(
        args,
        report,
        "\n".join(f"{r['path']}: {r['problem']}" for r in report)
        or f"{len(notes)} notes, nothing to report.",
    )
    return 1 if report else 0


def cmd_lint(args: argparse.Namespace) -> int:
    from kb.graph import KINDS, STALE_DAYS, lint, similar_pairs

    roots = [r for r in notes_roots(args) if r.exists()]
    notes = load_notes(roots)
    pairs = similar_pairs(open_index(args, with_embedder=False))
    findings = lint(
        notes,
        pairs,
        date.today(),
        args.stale_days or STALE_DAYS,
        writable=roots[0] if roots else None,
    )
    lines = []
    for kind in KINDS:
        found = [f for f in findings if f.kind == kind]
        if found:
            lines += ["", f"{kind} ({len(found)})"]
            lines += [f"  {f.name}: {f.detail}  ({f.path})" for f in found]
    emit(
        args,
        [f.as_dict() for f in findings],
        "\n".join(lines).strip() or f"{len(notes)} notes, nothing to tidy.",
    )
    return 0


def cmd_link(args: argparse.Namespace) -> int:
    from kb.graph import (
        LINK_MIN,
        LINKS_PER_RUN,
        apply_links,
        links_report,
        links_to_add,
        similar_pairs,
    )

    roots = [r for r in notes_roots(args) if r.exists()]
    if not roots:
        print("No notes folder found: " + ", ".join(str(r) for r in notes_roots(args)))
        return 1
    notes = load_notes(roots)
    minimum = args.min or float(os.environ.get("KB_LINK_MIN") or LINK_MIN)
    index = open_index(args, with_embedder=False)
    if index.conn.execute("SELECT 1 FROM chunks WHERE embedding IS NOT NULL").fetchone() is None:
        emit(args, [], "No note vectors to compare: kb link needs the semantic search.")
        return 0
    pairs = similar_pairs(index, minimum)
    plan = links_to_add(notes, pairs, roots[0], minimum, args.per_note or LINKS_PER_RUN)
    names = {str(n.path): n.name for n in notes}
    rows = [
        {"from": names.get(str(path), path.stem), "to": dst, "score": score, "path": str(path)}
        for path, added in sorted(plan.items(), key=lambda kv: str(kv[0]))
        for dst, score in added
    ]
    text = "\n".join(f"{r['from']} → {r['to']}  ({r['score']:.2f})" for r in rows)
    if args.apply and plan:
        written = apply_links(plan)
        report = roots[0] / ".curator" / f"{date.today().isoformat()}-links.md"
        report.parent.mkdir(exist_ok=True)
        content = links_report(plan, notes, date.today())
        if report.exists():
            content = report.read_text(encoding="utf-8").rstrip() + "\n\n" + content
        report.write_text(content, encoding="utf-8")
        text += f"\n{written} link(s) written; report in {report}"
    elif rows and not args.apply:
        text += "\nNothing written: add --apply to write them."
    emit(args, rows, text.strip() or "No link to add.")
    return 0


def site_path(args: argparse.Namespace) -> Path:
    if args.out:
        return args.out
    db = args.db or Path(os.environ.get("KB_DB") or DEFAULT_DB)
    return db.parent / "site.html"


def cmd_site(args: argparse.Namespace) -> int:
    from kb.graph import lint, similar_pairs
    from kb.site import render, site_data

    roots = [r for r in notes_roots(args) if r.exists()]
    notes = load_notes(roots)
    pairs = similar_pairs(open_index(args, with_embedder=False))
    today = date.today()
    findings = lint(notes, pairs, today, writable=roots[0] if roots else None)
    data = site_data(notes, roots, pairs, findings, today)
    out = site_path(args)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(render(data), encoding="utf-8")
    try:
        out.chmod(0o600)
    except OSError:
        pass
    if args.open:
        import webbrowser

        webbrowser.open(out.resolve().as_uri())
    emit(
        args,
        {"path": str(out), "notes": len(data["nodes"]), "links": len(data["links"])},
        f"{len(data['nodes'])} notes, {len(data['links'])} links,"
        f" {len(data['similar'])} similar pairs, {len(data['findings'])} to tidy: {out}",
    )
    return 0


def cmd_graph(args: argparse.Namespace) -> int:
    """The map from the index as it is (run ``kb index`` first), computed again only when
    the notes changed, and kept next to the index so the next run starts from it."""
    from kb.graph import GraphUnavailable, collect, refresh_map

    db = args.db or Path(os.environ.get("KB_DB") or DEFAULT_DB)
    index = open_index(args, with_embedder=False)
    try:
        graph, _, changed = refresh_map(collect(index), db.parent)
    except GraphUnavailable as exc:
        print(f"kb graph: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(graph, ensure_ascii=False, indent=2))
        return 0
    layout = graph["layout"]
    lines = [
        f"{len(graph['nodes'])} notes, {len(graph['links'])} links, {len(graph['similar'])}"
        f" similar pairs, {graph['dangling']} dangling; {len(graph['clusters'])} groups",
        f"layout {layout['method']} v{layout['version']}, rev {graph['rev']},"
        f" {'computed now' if changed else 'unchanged'} (last full layout {layout['full_at']})",
    ]
    lines += [f"  {c['id']:>4}  {c['size']:>4}  {c['label']}" for c in graph["clusters"]]
    alone = sum(1 for n in graph["nodes"] if n["cluster"] is None)
    if alone:
        lines.append(f"  {alone} note(s) in no group")
    print("\n".join(lines))
    return 0


def cmd_stats(args: argparse.Namespace) -> int:
    index = open_index(args, with_embedder=False)
    stats = index.stats()
    emit(
        args,
        stats,
        "\n".join(f"{k}: {v}" for k, v in stats.items()),
    )
    return 0


def cmd_extract(args: argparse.Namespace) -> int:
    day = args.day or date.today() - timedelta(days=1)
    summary = extract_day(day, args.projects, args.out)
    data = {
        "day": day.isoformat(),
        "sessions": len(summary.sessions),
        "repos": len({s.repo for s in summary.sessions}),
        "raw_bytes": summary.raw_bytes,
        "written_bytes": summary.written_bytes,
        "out_dir": str(summary.out_dir),
    }
    emit(
        args,
        data,
        f"{data['sessions']} sessions in {data['repos']} repositories,"
        f" {summary.raw_bytes / 1e6:.1f} MB of transcripts kept as"
        f" {summary.written_bytes / 1e6:.2f} MB in {summary.out_dir}",
    )
    return 0


def cmd_curate(args: argparse.Namespace) -> int:
    from kb.curate import (
        DEFAULT_MAX_NEW,
        DEFAULT_MODEL,
        curate_day,
        curate_material,
        runner_from_env,
        write_report,
    )

    day = args.day or date.today() - timedelta(days=1)
    roots = notes_roots(args)
    notes_root = roots[0]
    model = args.model or os.environ.get("KB_CURATE_MODEL") or DEFAULT_MODEL
    try:
        runner = runner_from_env(model)
    except ValueError as exc:
        print(f"kb curate: {exc}", file=sys.stderr)
        return 2
    max_new = args.max_new or int(os.environ.get("KB_CURATE_MAX") or DEFAULT_MAX_NEW)
    readonly = [r for r in roots[1:] if r.is_dir()]
    if args.material:
        report = curate_material(
            args.name or args.material.stem,
            args.material.read_text(encoding="utf-8", errors="replace"),
            day,
            notes_root,
            runner,
            max_new=max_new,
            readonly_roots=readonly,
        )
    else:
        report = curate_day(
            day,
            notes_root,
            runner,
            transcripts_dir=args.transcripts,
            max_new=max_new,
            projects_dir=args.projects,
            readonly_roots=readonly,
        )
    failed = bool(report.errors) and not (report.created or report.merged)
    if not args.material and (os.environ.get("KB_CURATE_MEDIA") or "on") != "off":
        from kb.look import DEFAULT_MAX_KEPT, curate_pictures

        # After the notes, and never a reason to curate the whole day again.
        curate_pictures(
            day,
            notes_root,
            runner,
            report,
            (args.transcripts or DEFAULT_TRANSCRIPTS) / day.isoformat(),
            readonly_roots=readonly,
            max_kept=int(os.environ.get("KB_CURATE_MEDIA_MAX") or DEFAULT_MAX_KEPT),
        )
        write_report(report, notes_root, day.isoformat())
    data = {
        "day": day.isoformat(),
        "batches": report.batches,
        "proposals": report.proposals,
        "created": report.created,
        "merged": report.merged,
        "dropped": report.dropped,
        "errors": report.errors,
        "notes_root": str(notes_root),
    }
    emit(args, data, report.markdown().rstrip())
    return 1 if failed else 0


def cmd_serve(args: argparse.Namespace) -> int:
    from kb.server import Knowledge, clone_if_needed, serve, unlock

    token = os.environ.get("KB_TOKEN", "")
    if len(token) < 16:
        print("Set KB_TOKEN (16 characters or more): every request must carry it.")
        return 1
    if args.repo_dir and not (args.repo_dir / ".git").is_dir():
        repo = os.environ.get("KB_REPO", "")
        if not repo:
            print(f"{args.repo_dir} is not a git clone and KB_REPO is not set.")
            return 1
        clone_if_needed(args.repo_dir, repo, os.environ.get("KB_GITHUB_TOKEN"))
    if args.repo_dir:
        unlock(args.repo_dir, os.environ.get("KB_CRYPT_KEY"))
    db = args.db or Path(os.environ.get("KB_DB") or DEFAULT_DB)
    knowledge = Knowledge(db, get_embedder(args.embed), notes_roots(args), args.repo_dir)
    every = args.pull_every
    if every is None:
        every = float(os.environ.get("KB_PULL_SECONDS") or 300)
    serve(knowledge, token, args.host, args.port, every)
    return 0


if __name__ == "__main__":
    sys.exit(main())
