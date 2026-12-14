#!/usr/bin/env python3
"""Hook for the headless filing session: what it may write in Notion is decided here.

The session's model reads a transcript and frames a guest controls, so every Notion write is
checked by this code against what the recorder decided before the session started:

  CALLREC_SCOPE_FILE (session_settings.py scope): the databases this call may be filed in, and
                     this Mac's own voice print lines.
  CALLREC_GUARD_FILE: what this session has seen and done (pages it created, pages it fetched
                     that sit directly in one of those databases, their data source ids).
  Both live in Support/guard, outside the call folder: the session can't write there.

  PostToolUse on notion-fetch:        a fetched database that is a destination: remember its data
                                      source id (the first <data-source> tag Notion puts at the
                                      top). A fetched page whose parent (its <ancestor-path>, which
                                      Notion puts before any page content) is a destination:
                                      remember the page: the one id the request names, and only
                                      when Notion's answer opens with that page's own tag. On a
                                      team-database page, also copy its "Voice print:" lines to
                                      CALLREC_VOICE_FILE for speakers.py learn. Lines from anywhere
                                      else never get there.
  PostToolUse on notion-create-pages: remember the pages that call created (the id/url of each
                                      returned page, never other ids in the response).
  PreToolUse on notion-create-file-upload (key screenshots, keyFrames on; never a re-file
                                      session): only a frame listed in keyframes.json
                                      (keyframes.chosen), by its file name, as JPEG, twice at most.
  PostToolUse on it:                  send the picture (keyframes/<name>, made from the recording)
                                      to the upload address Notion's answer gave, only when that is
                                      https://api.notion.com/v1/…/file_uploads/<that upload's id>/send,
                                      with only its authorization headers and no redirects; then
                                      remember the upload id. A write may show file-upload://<id>
                                      only for an id remembered so (every other id, or one written
                                      any other way, is refused).
  PreToolUse on notion-create-pages:  the parent must be one of this call's destinations, and once
                                      the session has written call.json (its call type, before any
                                      Notion write), the database that type goes to: an investor
                                      call can't land in the team database whatever it is called.
                                      No page at all for an empty call, nor for a personal
                                      one unless the owner sent personal calls to a database.
  PreToolUse on notion-update-page:   a page this session created: content and properties, any
                                      way. A page fetched in this session that sits directly in a
                                      destination (another Mac's page, an earlier attempt's, a
                                      Notion AI meeting note): only insert_content, update_content
                                      and update_properties, never a whole-page replace and never
                                      deleting its child pages; the call's type is fixed from then
                                      on, as it is after a create. Any other page: blocked. At most
                                      MAX_CHANGED such pages, and MAX_CREATED pages made, per session.
                                      No write anywhere deletes child pages (allow_deleting_content).
  All three writes:                   only the arguments listed below (the *_KEYS sets);
                                      an unknown one is refused, so a new Notion flag can't pass
                                      unread. No skills, templates or verification. Page and parent
                                      ids must be one plain id or one Notion link without a query.
  Both create and update:             only the tags a call page is written with (an allow-list:
                                      no <page url>, which moves that page under this one, no synced
                                      block, mail or file block); no image, embed, bookmark, mention,
                                      citation, file property or icon pointing outside Notion
                                      (rendering one would send data to that host); a "Voice
                                      print:" line, however escaped, only as this Mac's own line
                                      and only on a team-database page this session created.
  PreToolUse on notion-delete-pages:  only the one page this session created (the race loser).

A re-file session (refile.py: the owner changed a filed call's type in the app; or merge_parts.py
retire: a part joined a filed call, whose old page goes to the trash) has a scope with
"refile": the one page it may move or trash, the call's folder name and this Mac's number. Then:
  PostToolUse on notion-fetch:        that page, fetched directly from one of the owner's own call
                                      databases with this call's ID line on it (this folder, this
                                      Mac): it may be touched. Where it sits is recorded each time.
  PreToolUse on notion-move-pages:    only that page, only into the database the type now goes to,
                                      never adding properties there ("missing_properties": "omit").
  PreToolUse on notion-delete-pages:  only that page, and only when the call now stays on this Mac.
  PreToolUse on notion-update-page:   only that page, only update_properties, and only its one
                                      type property (Type, Category, Call type or Kind) set to a
                                      short plain text: the page's Type follows the call's type.
  PreToolUse on notion-create-pages:  never.
  PostToolUse on move, delete, update: what was done, for refile.py to check.

Any error on a PreToolUse path blocks the call (exit 2): a crash never lets a write through.
"""
import contextlib
import json
import os
import re
import sys
import unicodedata

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import notion_ids  # noqa: E402
import voice_lines  # noqa: E402
from notion_ids import DATA_SOURCE, ids  # noqa: E402

PARENT = re.compile(r'\s*<parent-data-source url="collection://([0-9a-f-]{32,36})"[^\n]*\n'
                    r'<ancestor-2-database url="[^"\n]*?([0-9a-f]{32}|[0-9a-f-]{36})(?:\?[^"\n]*)?"', re.I)
# update-page commands that leave the rest of a page as it is (allowed on pages this session
# didn't create). Anything else, replace_content included, only on its own pages.
SAFE_UPDATES = {"insert_content", "update_content", "update_properties"}
# The arguments each write may carry. Anything else is refused.
ANY_KEYS = {"instructions_version", "skill"}
CREATE_KEYS = ANY_KEYS | {"parent", "pages", "allow_async"}
NEW_PAGE_KEYS = {"properties", "content", "icon", "cover", "full_width", "preserve_internal_links",
                 "is_skill", "as_template"}   # the last two only as false, see check_flags
DELETE_KEYS = ANY_KEYS | {"page_ids", "user_confirmed"}
MOVE_KEYS = ANY_KEYS | {"page_or_database_ids", "new_parent", "missing_properties"}
UPDATE_KEYS = ANY_KEYS | {"page_id", "command", "allow_async", "icon", "cover", "is_skill"}
COMMAND_KEYS = {"update_properties": {"properties", "full_width", "small_text"},
                "update_content": {"content_updates", "allow_deleting_content"},
                "replace_content": {"new_str", "allow_deleting_content"},
                "insert_content": {"content", "position"}}
INNER_KEYS = {"content_updates": {"old_str", "new_str", "replace_all_matches"}, "position": {"type", "anchor"}}
PARENT_KEYS = ("database_id", "data_source_id", "page_id")
# Images and media tags are read strictly: each one must be written in one plain form this check
# reads whole, or it is refused. Everything is bounded, so crafted input can't outrun the hook's
# timeout (a hook that times out doesn't block).
# Any tag: Notion's own (<callout icon=…>, <page>, <video><source src=…>) can load addresses too.
TAG_START = re.compile(r"<([A-Za-z][\w:-]{0,40})")
TAG = re.compile(r"""<[A-Za-z][\w:-]{0,40}"""
                 r"""((?:\s+[\w:-]{1,40}(?:\s*=\s*(?:"[^"<>]{0,4000}"|'[^'<>]{0,4000}'))?){0,30})\s*/?>""")
TAG_ATTR = re.compile(r"""([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')""")
URL_ATTRS = {"source", "src", "url", "href", "link", "srcset", "poster", "data", "background", "xlink:href",
             "icon", "cover", "image", "discussion-urls"}
# The tags a call page is written with (Notion's own text, list, table and toggle tags, a
# mention, a date, and media whose address is checked below). Any other tag that carries an
# attribute, or that Notion knows (NOTION_TAGS), is refused: an allow-list, so a tag Notion adds
# later can't pass unread. <page url=…> names an existing page and moves it under this one, a
# synced block reference writes into another page, <mail> sends.
TEXT_TAGS = {"b", "i", "s", "u", "span", "p", "br", "h1", "h2", "h3", "h4", "quote", "toggle", "ul", "ol",
             "li", "todo", "callout", "equation", "table-of-contents", "table", "colgroup", "col", "tr",
             "th", "td", "columns", "column", "date", "details", "summary", "empty-block", "a"}
MEDIA_TAGS = {"image", "img", "video", "audio", "source", "embed", "bookmark"}
MENTION_TAGS = {"mention", "mention-user", "mention-page", "mention-database", "mention-data-source",
                "mention-agent", "mention-date"}
ALLOWED_TAGS = TEXT_TAGS | MEDIA_TAGS | MENTION_TAGS
# Tags Notion reads that a call page never needs: refused even bare (a bare unknown tag, such as
# "List<Int>" in a transcript, is saved as text).
NOTION_TAGS = {"page", "database", "folder", "file", "pdf", "synced-block", "synced-block-reference",
               "synced_block", "synced_block_reference", "custom-block", "mail", "tabs", "tab",
               "meeting-notes", "external_object_instance", "external-object-instance", "link-preview",
               "link_preview", "unknown", "iframe", "object", "picture", "track", "link", "meta", "svg",
               "use", "input", "body", "div", "form", "script", "style"}
# Tags Notion or a browser load something for, or act on: one of these not written plainly is refused.
LOADING_TAGS = MEDIA_TAGS | NOTION_TAGS | MENTION_TAGS | {"callout", "table", "td", "th", "span", "a"}
# What a mention may name: a person, agent, group or data source, or a Notion page.
MENTION_SCHEMES = re.compile(r"(?:user|agent|group|collection)://[\w-]{1,80}\Z")
CITATION_MOST = 2000   # characters inside one [^…] citation
# Tags a reader knows: in one this check can't read whole, every attribute counts (LOOSE_ATTR).
KNOWN_TAGS = ALLOWED_TAGS | NOTION_TAGS
# One attribute right after a tag's name, as a tag is written: white space or / before it
# (<li/icon=…> is read as <li icon=…>), then its name and maybe a value: quoted, or unquoted
# right after the = (name=value). For a name no reader knows ("<SLA today"), only these count.
ATTR_TOKEN = re.compile(r"""[\s/]+([\w:-]{1,40})(?:\s*=\s*(["'])|=([^\s>]*))?""")
# An attribute anywhere in a known tag this check can't read ("<li . icon=…", "<li\n icon=…"):
# white space, a quote, / , ; ! or | before its name (never ? or &, so a link's query never
# counts), then = and a value: a quote (curly ones too), or the text up to white space or >.
LOOSE_ATTR = re.compile(r"""(?<![^\s"'`“”‘’/,;!|])[\w:-]{1,40}\s*=\s*(?:(["'`“”‘’„«])|([^\s>]+))""")
# Where a piece of a tag this check can't read ends: its >, a blank line (a tag never spans one),
# or the next tag, read as its own piece (so each part of the text is read once).
TAG_STOP = re.compile(r">|\n[^\S\n]*\n|<(?=[A-Za-z])")
# What outside_address() reads as a host. Dots other scripts write (。．｡) are read as dots.
OTHER_DOTS = re.compile(r"[。．｡]")
# A host name: a dot, then a label led by a letter, two characters or more (acme.example, x.co,
# xn--80ak6aa92e.com). Not e.g., 3.5, fn.1 or v2.0.1.
NAMED_HOST = re.compile(r"\.[^\W\d_][\w-]+")
# A host written as numbers (127.1, 203.0.113.5, 0x7f.1, 3232235777, 0x7f000001, [2001:db8::1]) or
# localhost: an address only with a path, query, fragment or port after it, which could carry
# data. Alone, 1.2.3.4 is a version (and a shorter number than 8 digits is no host anyone has).
NUMBER_HOST = re.compile(r"localhost|(?:0x[0-9a-f]+|\d+)(?:\.(?:0x[0-9a-f]+|\d+)){1,3}|\d{8,}|0x[0-9a-f]+"
                         r"|\[[0-9a-f:.]+\]", re.I)
# A file next to the page (still.png, summary.v2.png, chart+final.png): a name and nothing after it.
FILE_NAME = re.compile(r"[^/?#@:]+\.(?:jpe?g|png|gif|webp|heic|svg|mp4|m4a|wav|mp3|pdf)", re.I)
# In running text (a citation with words) only a word written as a link counts: one with a path,
# query, fragment or %-escape, a scheme, or www. or xn-- at its start. "Node.js",
# "dana@acme.example", 10:30, 1.2.3.4 and "e.g." there are words.
LINKISH = re.compile(r"[/\\?#%]|[a-z]:(?![\d\s]|$)|^(?:www|xn--)", re.I)
# A word of running text that names a host even without a path: a host name whose last label is
# two letters or more, and that has a hyphen, three labels or more, or a port (data could ride in
# the host: secret-token.attacker.example, 1x.attacker.example, attacker.example:8080). Not
# "Node.js", "acme.com" or "e.g.": two labels alone are a word, a trade-off so that "[^see acme.com
# pricing]" is still a citation. A dotted name of three words ("[^see org.apache.kafka docs]")
# counts as a host too: write it outside the citation.
HOST_WORD = re.compile(r"((?:[^\W_][\w-]*[.。．｡]){1,10}[^\W\d_]{2,63})(:\d{1,5})?")
# A citation with no white space is read as an address only when it could be one: a /, two \
# before a name, http(s):, a %-escape, a host name (a dot and two letters), an IPv4 address or a
# long number. So regex classes ([^>]+, [^@]+, [^\\]) and labels ([^note:1], [^Q3:2026],
# [^C:\Users\dana]) are text.
CITATION_ADDRESS = re.compile(r"/|\\{2}\w|https?:|%[0-9a-f]{2}|[\w-][.。．｡][^\W\d_]{2}|\d{1,3}(?:[.。．｡]\d{1,3}){3}|^\d{8,}"
                              r"|^0x[0-9a-f]|^localhost", re.I)
MD_IMAGE = re.compile(r"!\[[^\[\]\n]{0,500}\]\(\s*<?([^\s()<>\[\]]{1,2000})>?\s*\)")
MAX_MEDIA = 2000
# A bigger write is refused before anything is read: crafted text could otherwise outrun the
# hook's timeout, and a timed-out hook doesn't block. A long transcript is far below this.
MAX_TEXT = 400_000
# Properties that make Notion load a picture from an address: same rule as images.
PICTURE_KEYS = ("cover", "icon")
DATABASE_HEAD = re.compile(r'<(page|database)\s+url="\{?\{?([^"}]+)', re.I)
PAGE_URL = re.compile(r"https://(?:www\.)?(?:notion\.so|app\.notion\.com)/[^\s\"'<>)]*")
KEYS = ("created", "parents", "team", "dest", "pages",   # parents: "<page>:<parent id>"
        "refile_ok", "located", "moved", "trashed",
        "retyped",   # a re-file session set the page's type property
        "options",   # "<type property>:<option name>" (as compared) seen in a fetch of the database a re-file session moves into
        "gone",      # a re-file session's page, seen in the trash (or not there) by a fetch after trashing it
        "legacy",    # a re-file session's page carries this folder's ID line, but no Mac number (an older recorder's)
        "updated",   # pages this session didn't create and was let to change
        "dsmap",   # "<data source id>:<database id>" of each destination database fetched
        "typed",   # the call type (casefolded) call.json said when this session first made or changed a page
        "inside",  # "<page>:<database or data source id>" of each page fetched directly in a destination   # a re-file session's (located: "<page>:<database id>")
        "uploads",       # key screenshots this session uploaded (file upload ids, no dashes): only these may go on a page
        "upload_tries")  # "<file name>:ask-<n>" for each upload asked for, "<file name>:<upload id>" for each Notion made
# How many pages one filing session may create, and change without having created them (its own
# earlier attempt's page, the winner's page it adds a line to, a meeting note it claims).
MAX_CREATED = 3
MAX_CHANGED = 3
WRITES = ("notion-create-pages", "notion-update-page", "notion-delete-pages", "notion-move-pages")
# The call's key screenshots (keyframes.py): the filing session asks Notion for an upload by a
# chosen frame's file name, and this guard (PostToolUse) sends the picture itself; the model never
# sends a file. A page may then show it as ![caption](file-upload://<id>), only an id uploaded so.
UPLOAD_TOOL = "notion-create-file-upload"
UPLOAD_KEYS = {"filename", "content_type"}
UPLOAD_HOST = "api.notion.com"
UPLOAD_PATH = re.compile(r"/v1/(?:mcp/)?file_uploads/([0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12})/send\Z", re.I)
UPLOAD_ID = re.compile(r"[0-9a-f]{8}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{4}-?[0-9a-f]{12}\Z", re.I)
# An uploaded file's address on a page. Read wherever the write may carry one (any text, attribute,
# property), and every such id must be one this session uploaded.
UPLOAD_REF = re.compile(r"file-upload://([0-9a-f-]{32,36})(?![0-9a-z-])", re.I)
UPLOAD_HEADERS = {"authorization", "notion-version"}
UPLOAD_TIMEOUT = 60
UPLOAD_MOST = 2   # tries a session gets per screenshot (keyframes.MOST of them)


def parent_of(text):
    """(data source id, database id) of a fetched page that sits directly in a database, from
    the first <ancestor-path> (Notion writes it before the page's own content), else None. Only a
    path before the page's <properties> or <content counts: one further on is the page's own text."""
    head = text.split("<content", 1)[0].split("<properties", 1)[0].split("<ancestor-path>", 1)
    if len(head) != 2 or "</ancestor-path>" not in head[1]:
        return None
    m = PARENT.match(head[1])
    return (notion_ids.norm(m.group(1)), notion_ids.norm(m.group(2))) if m else None


def strings(obj):
    """Every string inside a tool input, decoded (so \\r, \\u2028 and the like are real characters)."""
    if isinstance(obj, str):
        yield obj
    elif isinstance(obj, dict):
        for k, v in obj.items():
            yield str(k)
            yield from strings(v)
    elif isinstance(obj, list):
        for v in obj:
            yield from strings(v)


def under(obj, key):
    """Every value stored under `key` anywhere in a tool input."""
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k == key:
                yield v
            yield from under(v, key)
    elif isinstance(obj, list):
        for v in obj:
            yield from under(v, key)


def field(inp, key):
    """A top-level argument, also when the tool wraps its arguments in "data"."""
    v = inp.get(key)
    if v is None and isinstance(inp.get("data"), dict):
        v = inp["data"].get(key)
    return v


def args(inp):
    """A write's arguments as one dict, also when the tool wraps them in "data". An argument
    given both ways must be the same in both: Notion could read either copy."""
    if "data" not in inp:
        return inp
    data = inp["data"]
    top = {k: v for k, v in inp.items() if k != "data"}
    if not isinstance(data, dict) or any(top[k] != data[k] for k in top.keys() & data.keys()):
        block("Blocked: an argument is given twice with different values (at the top level and inside \"data\"). "
              "Give it once.")
    return {**top, **data}


def target_id(v, collection=False):
    """The one Notion id `v` names, normalised, or None: a plain id (32 hex digits, or dashed
    8-4-4-4-12), or a Notion link without a query or fragment that holds exactly one id.
    A data source may also be written collection://<id>."""
    from urllib.parse import unquote, urlsplit
    if not isinstance(v, str):
        return None
    if collection and v.startswith("collection://"):
        v = v[len("collection://"):]
    if notion_ids.ID.fullmatch(v):
        return notion_ids.norm(v)
    if not notion_ids.NOTION.match(v) or re.search(r"[\s?#@\\]", v):
        return None
    try:
        path = urlsplit(v).path
    except ValueError:
        return None
    found = ids(path) | ids(unquote(path))   # an id hidden by %-escapes counts as a second one
    return found.pop() if len(found) == 1 else None


def parent_id(a):
    """The id of the one database or data source a create call names as its parent, or None."""
    p = a.get("parent")
    if not isinstance(p, dict):
        return None
    keys = [k for k in p if k != "type"]
    if len(keys) != 1 or keys[0] not in PARENT_KEYS or p.get("type", keys[0]) != keys[0]:
        return None
    return target_id(p[keys[0]], collection=keys[0] == "data_source_id")


def only(d, allowed, what):
    extra = sorted(str(k) for k in d.keys() - allowed)
    if extra:
        block(f"Blocked: {what} may not carry \"{extra[0][:40]}\". Leave it out.")


def check_flags(inp):
    """Flags that turn a page into something else, wherever they sit in the input."""
    for key in ("is_skill", "as_template"):
        if any(v is not False and v is not None for v in under(inp, key)):
            block(f"Blocked: \"{key}\" is not for filing a call: no skills and no templates. Leave it out.")
    if any(v is not None for v in under(inp, "template_id")):
        block("Blocked: no templates. Leave \"template_id\" out and write the page content yourself.")


def check_shape(name, inp):
    """Only the arguments this guard knows, per tool and command. Needs no state."""
    a = args(inp)
    check_flags(inp)
    if name.endswith("notion-create-pages"):
        only(a, CREATE_KEYS, "a create call")
        if a.get("allow_async") not in (None, False):
            # An async create answers with a task, not the page: the guard couldn't record the page
            # as this session's own (its voice line, trashing it after losing a race).
            block("Blocked: create pages with \"allow_async\": false, so the new page comes back at once.")
        pages = a.get("pages")
        if not isinstance(pages, list) or not pages or not all(isinstance(p, dict) for p in pages):
            block("Blocked: \"pages\" must be a list of the pages to create.")
        for p in pages:
            only(p, NEW_PAGE_KEYS, "a new page")
    elif name.endswith("notion-update-page"):
        cmd = a.get("command")
        if cmd == "apply_template":
            block("Blocked: no templates. Write the page content yourself.")
        if cmd == "update_verification":
            block("Blocked: this session may not verify or unverify pages.")
        if not isinstance(cmd, str) or cmd not in COMMAND_KEYS:
            block("Blocked: the update command must be one of insert_content, update_content, update_properties "
                  "or (only on a page this session created) replace_content.")
        only(a, UPDATE_KEYS | COMMAND_KEYS[cmd], f"a {cmd} update")
        ups = a.get("content_updates", [])
        if not isinstance(ups, list) or not all(isinstance(u, dict) for u in ups):
            block("Blocked: \"content_updates\" must be a list of {old_str, new_str} edits.")
        for u in ups:
            only(u, INNER_KEYS["content_updates"], "a content edit")
        if isinstance(a.get("position"), dict):
            only(a["position"], INNER_KEYS["position"], "a position")
        if any(v not in (None, False) for v in under(inp, "allow_deleting_content")):
            # Filing a call never removes a subpage or database: with this, an edit that leaves a
            # <page> tag out trashes that page (and one moved under this page first, with it).
            block("Blocked: filing a call never deletes child pages or databases. Leave \"allow_deleting_content\" out.")
    elif name.endswith("notion-move-pages"):
        only(a, MOVE_KEYS, "a move call")
        p = a.get("new_parent")
        if not isinstance(p, dict):
            block("Blocked: \"new_parent\" must name the database to move the page into.")
    else:
        only(a, DELETE_KEYS, "a delete call")


def move_parent(a):
    """The id of the one database or data source a move call names as the new parent, or None."""
    p = a.get("new_parent")
    if not isinstance(p, dict):
        return None
    keys = [k for k in p if k != "type"]
    if len(keys) != 1 or keys[0] not in ("database_id", "data_source_id") or p.get("type", keys[0]) != keys[0]:
        return None
    return target_id(p[keys[0]], collection=keys[0] == "data_source_id")


def failed(resp):
    """The tool answered with an error (then nothing was done)."""
    if isinstance(resp, dict) and resp.get("isError") is True:
        return True
    if isinstance(resp, list) and any(isinstance(x, dict) and x.get("isError") is True for x in resp):
        return True
    t = text_of(resp).lstrip().lower()
    return t.startswith(("error", "failed", "mcp error", "{\"error"))


ID_MAC = re.compile(r"Mac\s*\\?#\s*(\d+)")
# The property a re-file session may set on the call's page, and nothing else on it.
TYPE_PROPS = {"type", "category", "call type", "kind"}


def filed_by(text, folder):
    """What follows "Filed by:" on each ID line that names this folder, up to "(took over …"."""
    if not folder:
        return []
    # Notion may escape "_" in what it returns.
    name = r"\\?_".join(re.escape(x) for x in folder.split("_"))
    out = []
    for m in re.finditer(r"Folder:\s*" + name + r"\s*·\s*Filed by:([^\n]{0,300})", text):
        # A page taken over from this Mac names it later, "(took over from …'s Mac #N)": not the filer.
        out.append(re.split(r"\(\s*took over", m.group(1), maxsplit=1, flags=re.I)[0])
    return out


def id_line(text, folder, mac):
    """The page carries this call's ID line: filed from this folder by this Mac (or taken over by it).
    The Mac's number is the last "Mac #N" before any "(took over": an owner's name may itself hold
    "(" or "#" ("Alex (Work)'s Mac #123456")."""
    if not folder or not mac:
        return False
    for who in filed_by(text, folder):
        nums = ID_MAC.findall(who)
        if nums and nums[-1] == str(mac):
            return True
    return False


def id_line_without_mac(text, folder):
    """This folder's ID line is there, but names no Mac number: a page an older recorder filed."""
    lines = filed_by(text, folder)
    return bool(lines) and not any(ID_MAC.search(who) for who in lines)


def call_type():
    """The call type the filing session wrote in call.json (CALLREC_CALL_DIR), or None."""
    d = os.environ.get("CALLREC_CALL_DIR", "")
    if not d:
        return None
    try:
        with open(os.path.join(d, "call.json")) as f:
            t = json.load(f).get("call_type")
    except Exception:
        return None
    return t.strip() if isinstance(t, str) and t.strip() else None


def type_place(scope, st, what):
    """The database ids call.json's type goes to (None with an older scope file); blocks when there
    is no type yet, when the type changed after this session made a page, or when it has no database."""
    places = scope.get("places")
    if places is None:
        return None   # an older scope file
    t = call_type()
    if t is None:
        block(f"Blocked: write call.json first (step 3: its \"call_type\", as text), then {what} in the database that type goes to.")
    if st["typed"] and t.casefold() not in st["typed"]:
        block(f"Blocked: call.json said {sorted(st['typed'])[0]!r} when this session made or changed its page, and says {t!r} now. "
              "A call has one type: put call.json back, or stop and say why the type is wrong.")
    if t.casefold() == "empty":
        block("Blocked: an empty call never goes to Notion. Write result.json as step 3 says and stop.")
    hit = [k for k in places if k.casefold() == t.casefold()]
    if t.casefold() == "personal" and not (len(hit) == 1 and places[hit[0]]):
        # Only the owner's own setting (sharing.personal, in the scope as "personal") opens a
        # database to personal calls: never the default's.
        block("Blocked: a personal call never goes to Notion here. Write result.json as step 3 says and stop.")
    want = places[hit[0]] if len(hit) == 1 else scope.get("default", set())
    if not want:
        block(f"Blocked: call.json says the call is {t!r}, and {t!r} calls don't go to a Notion database"
              f"{'' if hit else ' (or it is not one of the call types listed in step 3)'}. Follow step 3 for that type.")
    return t, want


def check_type_place(parent, scope, st):
    """A new page goes into the database its call type goes to (call.json), never another one in
    scope."""
    tw = type_place(scope, st, "create the page")
    if tw is None:
        return
    t, want = tw
    if parent in want or any(f"{parent}:{w}" in st["dsmap"] for w in want):
        return
    block(f"Blocked: call.json says the call is {t!r}, and {t!r} calls go to another database than this one. "
          "Create the page in the database step 3 gives for that type (fetch it first).")


def check_page_place(page, scope, st):
    """A page this session didn't create (another Mac's, a meeting note it claims) is changed only
    when it sits in the database the call's type goes to: a private call's notes never go onto a
    team page. Returns that type (None with an older scope file)."""
    tw = type_place(scope, st, "change a page")
    if tw is None:
        return None
    t, want = tw
    seen = {x.split(":", 1)[1] for x in st["inside"] if x.split(":", 1)[0] == page}
    if seen & want or any(f"{x}:{w}" in st["dsmap"] for x in seen for w in want):
        return t
    block(f"Blocked: call.json says the call is {t!r}, and this page is in another database than {t!r} calls go to. "
          "Leave it alone: file this call in the database step 3 gives for its type.")


def team_ids():
    import cfg
    return notion_ids.team_ids(cfg.load())


def read_state(path):
    """The guard's record at `path` (CALLREC_GUARD_FILE) as a set of strings for each of KEYS, or
    None when there is none to read. The one reader of that file: session_settings reads it here too."""
    try:
        with open(path) as f:
            st = json.load(f)
    except Exception:
        return None
    if isinstance(st, list):   # older format: just the created ids
        st = {"created": st}
    if not isinstance(st, dict):
        return None
    return {k: {v for v in st.get(k, []) if isinstance(v, str)} if isinstance(st.get(k, []), list) else set()
            for k in KEYS}


def load(path):
    return read_state(path) or {k: set() for k in KEYS}


def save(path, st):
    import util
    util.atomic_write_json(path, {k: sorted(v) for k, v in st.items()})


def load_scope():
    """The scope process.sh wrote for this session, or None."""
    path = os.environ.get("CALLREC_SCOPE_FILE", "")
    try:
        with open(path) as f:
            s = json.load(f)
        out = {"destinations": {notion_ids.norm(x) for x in s.get("destinations", []) if isinstance(x, str)},
               "voice_lines": {x for x in s.get("voice_lines", []) if isinstance(x, str)}, "refile": None,
               "places": None, "default": set()}
        if isinstance(s.get("places"), dict):
            out["places"] = {k: {notion_ids.norm(x) for x in v if isinstance(x, str)}
                             for k, v in s["places"].items() if isinstance(k, str) and isinstance(v, list)}
            out["default"] = {notion_ids.norm(x) for x in s.get("default", []) if isinstance(x, str)}
        rf = s.get("refile")
        if rf is not None:
            # A re-file scope that doesn't read whole allows nothing (refile_scope() blocks it).
            ok = isinstance(rf, dict) and isinstance(rf.get("page"), str) and rf.get("action") in ("move", "trash") \
                and isinstance(rf.get("folder"), str) and isinstance(rf.get("owner_dbs"), list)
            out["refile"] = {"page": notion_ids.norm(rf["page"]) if notion_ids.ID.fullmatch(rf["page"]) else "",
                             "action": rf["action"], "folder": rf["folder"], "mac": str(rf.get("mac", "")),
                             "retype": rf.get("retype") is True,
                             "type_label": rf["type_label"] if isinstance(rf.get("type_label"), str) else "",
                             "owner_dbs": {notion_ids.norm(x) for x in rf["owner_dbs"] if isinstance(x, str)}} if ok else {"page": ""}
        return out
    except Exception:
        return None


@contextlib.contextmanager
def locked(path):
    """One hook at a time per session: parallel tool calls each load, change and save the state."""
    import fcntl
    fd = os.open(path + ".lock", os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def text_of(resp):
    """The text of an MCP tool response (a list of content blocks, a dict, or a string)."""
    if isinstance(resp, str):
        try:
            return text_of(json.loads(resp))
        except Exception:
            return resp
    if isinstance(resp, list):
        return "\n".join(text_of(x) for x in resp)
    if isinstance(resp, dict):
        if isinstance(resp.get("text"), str):
            return text_of(resp["text"]) if resp["text"].lstrip().startswith("{") else resp["text"]
        return "\n".join(text_of(v) for v in resp.values() if isinstance(v, (str, list, dict)))
    return ""


def payloads(resp):
    """The parts of a tool response: parsed JSON values, or plain text where it isn't JSON."""
    if isinstance(resp, str):
        try:
            parsed = json.loads(resp)
        except Exception:
            yield resp
            return
        if isinstance(parsed, (list, dict)):
            yield from payloads(parsed)
    elif isinstance(resp, list):
        for x in resp:
            yield from payloads(x)
    elif isinstance(resp, dict):
        if isinstance(resp.get("text"), str) and set(resp) <= {"type", "text", "annotations"}:
            yield from payloads(resp["text"])   # an MCP content block
        elif isinstance(resp.get("content"), list) and set(resp) <= {"content", "isError", "structuredContent", "_meta"}:
            yield from payloads(resp["content"])   # a whole MCP result, as Codex's hooks pass it
        else:
            yield resp


def created_ids(resp, inp):
    """The pages a notion-create-pages call returned: each returned page's own id/url, so an id
    elsewhere in the response (a relation a template filled, a resolved data source) never counts."""
    found = set()
    for p in payloads(resp):
        if isinstance(p, dict):
            items = p["pages"] if isinstance(p.get("pages"), list) else p["results"] if isinstance(p.get("results"), list) else [p]
            for x in items:
                if isinstance(x, dict):
                    for k in ("id", "url"):
                        if isinstance(x.get(k), str):
                            found |= ids(x[k])
        elif isinstance(p, str):
            found |= {i for u in PAGE_URL.findall(p) for i in ids(u)}   # plain text: page links only
    return found - ids(inp)


def block(msg):
    print(msg, file=sys.stderr)
    sys.exit(2)


def outside_address(u, in_text=False, alone=False):
    """True when `u` may be read as an address outside Notion: the one rule for every place a
    reader may load or fetch something (an image's or a tag attribute's address, a citation).

    An address: a scheme (%-escaped too) other than http(s) on Notion's own hosts, or Notion's
    image proxy fetching some other address; //host, or a backslash for a / (read as one); a user
    (user@host); a host name with no scheme (attacker.example/x: a reader may complete it to
    https://), dots of other scripts included; a host written as numbers (127.1/x, 3232235777?d=,
    0x7f000001#x, [2001:db8::1]/p) or localhost, with something after it; an entity, white space
    or < > inside (readers undo or end those differently). Not one: a path on Notion itself
    (/icons/x.svg), a file next to the page (still.png), an emoji or a footnote's number, a time
    (10:30), a version (1.2.3, 1.2.3.4: alone it carries nothing) or a plain number.

    `in_text`: `u` is one word of running text (a citation with words). Then only a word written
    as a link (LINKISH) or a host name that can't be an ordinary word (HOST_WORD) counts: there
    "Node.js", "acme.com" and "dana@acme.example" are words.
    `alone`: `u` is all of an image's, an attribute's or a citation's address. Then a host written
    as numbers counts with nothing after it too (a reader may complete 203.0.113.5 to http://)."""
    from urllib.parse import unquote, urlsplit
    u = u.strip()
    if in_text and not LINKISH.search(u):
        m = HOST_WORD.fullmatch(u.strip("()[]{}<>\"'.,;:!?"))
        return m is not None and ("-" in m.group(1) or len(OTHER_DOTS.sub(".", m.group(1)).split(".")) > 2
                                  or m.group(2) is not None)
    if u.startswith("{{") and u.endswith("}}"):   # how Notion writes addresses in its own tags
        u = u[2:-2].strip()
    if u.startswith("<"):
        u = u[1:]
    if u.endswith(">"):
        u = u[:-1]
    if UPLOAD_REF.fullmatch(u):
        return False     # a file uploaded to Notion itself; main() checks it is one of this session's
    bare = "".join(ch for ch in u if unicodedata.category(ch) not in ("Cc", "Cf"))
    if bare != u and re.search(r"[./\\:%@]", bare):
        return True      # a control or format character in an address: readers drop or read these
                         # differently. (A joined emoji, 🧑‍💻, has them too and stays an icon.)
    if not u or re.search(r"[\s<>]|&[#\w]{1,30};", u):
        return True
    u = u.replace("\\", "/")
    try:
        parts = urlsplit(u)
        host = parts.hostname or ""
    except ValueError:
        return True
    if parts.scheme or u.startswith("//") or parts.netloc:
        rest = unquote(unquote(parts.path + "?" + parts.query + "#" + parts.fragment))
        return (parts.scheme.lower() not in ("http", "https") or not notion_ids.notion_host(host)
                or "@" in parts.netloc or re.search(r"(^|/)image/|https?(:|%3a)|%2f%2f|//", rest, re.I) is not None)
    plain = OTHER_DOTS.sub(".", unquote(unquote(u)).replace("\\", "/"))
    if re.search(r"https?:|^//|@|:/|^[a-z][\w+.-]*:", plain, re.I):   # a scheme or a user, once %-escapes are undone
        return True
    if plain.startswith("/") or FILE_NAME.fullmatch(plain):
        # A path on Notion itself, but not its image proxy (/image/<some address>).
        return re.search(r"(^|/)image/", plain, re.I) is not None
    host, after = re.match(r"([^/?#]*)(.*)", plain, re.S).groups()
    host, port = re.match(r"(.*?)(:\d+)?\Z", host, re.S).groups()
    return NAMED_HOST.search(host) is not None or bool((after or port or alone) and NUMBER_HOST.fullmatch(host))


def attrs_after_name(piece):
    """An attribute right after a tag's name, as a tag is written, with a quoted value or an
    address (" icon=https://…", "/url=…"). Linear: each token moves on."""
    pos = 0
    while pos < len(piece):
        m = ATTR_TOKEN.match(piece, pos)
        if not m:
            break
        if m.group(2) or (m.group(3) and outside_address(m.group(3))):
            return True
        pos = m.end()
    return False


def unreadable_tag(name, piece, known):
    """A piece of a tag this check can't read whole (the text after `name`, up to its >, a blank
    line or the next tag) that may load something: a loading tag's name on its own, or an
    attribute with a quoted value or an address. In a tag a reader knows (`known`), any attribute
    anywhere in it counts; after a name no reader knows ("<SLA today; cfg = 'prod'"), only those
    right after the name."""
    if (not piece or piece[0].isspace() or piece[0] == "/") and name.lower() in LOADING_TAGS:
        return True
    if known:
        return any(m.group(1) or outside_address(m.group(2)) for m in LOOSE_ATTR.finditer(piece))
    return attrs_after_name(piece)


def outside_links(texts):
    """Image/embed/bookmark/file targets that are not Notion's own (rendering one sends a request
    to that host); plain links in text are fine (a meeting URL, a calendar link). An image, or a
    tag that loads something, that isn't written in the one plain form read here is refused too."""
    bad, seen = [], {}

    def address(u, in_text=False):
        # Remembered for this call: overlapping citations read the same words again.
        k = (u, in_text)
        if k not in seen:
            seen[k] = outside_address(u, in_text=in_text, alone=not in_text)
        return seen[k]

    for t in texts:
        norm = voice_lines.normalise(t)
        if len(norm) > 20 * MAX_TEXT:
            return ["text that grows too much when normalised"]
        # The text as written, and as a reader that undoes escapes and entities might see it.
        # Only the first is read for tags that aren't whole: "&lt;SLA" is text, as the advice
        # in check_media() says.
        for s, raw in ((t, True),) + (((norm, False),) if norm != t else ()):
            targets, n, p = [], 0, s.find("![")
            while p != -1:
                n += 1
                if n > MAX_MEDIA:
                    return ["more images than this check reads"]
                m = MD_IMAGE.match(s, p)
                if m:
                    targets.append(m.group(1))
                else:
                    bad.append('"![" that isn\'t a plain ![alt](address) image (write "! [" if it is just text)')
                p = s.find("![", p + 2)
            # A tag not written whole is read in pieces, one from each "<name" to the next stop
            # (TAG_STOP). Pieces cut by the next "<name" belong to one tag (a browser reads
            # "<li . <x , icon=…>" as one <li>), which counts once its > comes before a blank
            # line: "a<b, then c = 'd'" is text. A known tag never closed counts only with an
            # attribute right after its name ("<li icon=https://…" at the end of an edit), and a
            # loading tag (LOADING_TAGS) with nothing after its name or any attribute in it ("<img"
            # or '<img . src="…"' at the end of an edit or before a blank line: the next edit may
            # close it).
            run = None   # [first name, known, may load, as written, open loading tag] of a tag not closed yet
            for i, m in enumerate(TAG_START.finditer(s)):
                if i >= 20 * MAX_MEDIA:
                    return ["more tags than this check reads"]
                whole = TAG.match(s, m.start())
                if whole is None:
                    if not raw:
                        continue
                    low = m.group(1).lower()
                    e = TAG_STOP.search(s, m.end())
                    piece = s[m.end():e.start() if e else len(s)]
                    if run is None and piece[:1] in (".", "@") and (
                            low not in KNOWN_TAGS and low not in LOADING_TAGS or not LOOSE_ATTR.search(piece)):
                        # <mail@x.example> (an address in text), i <a.length: not tags. A tag a
                        # reader knows with an attribute further on (<img. src="…">) still counts.
                        continue
                    if run is None:
                        known = low in KNOWN_TAGS
                        run = [m.group(1), known, False, known and attrs_after_name(piece), False]
                    run[1] = run[1] or low in KNOWN_TAGS
                    run[2] = run[2] or unreadable_tag(m.group(1), piece, run[1])
                    run[4] = run[4] or low in LOADING_TAGS and (not piece.strip() or any(
                        a.group(1) or outside_address(a.group(2)) for a in LOOSE_ATTR.finditer(piece)))
                    stop = e.group() if e else ""
                    if run[2] if stop == ">" else (run[3] or run[4]) and not stop.startswith("<"):
                        bad.append(f"a <{run[0][:20]}> tag this check can't read")
                    if not stop.startswith("<"):
                        run = None
                    continue
                if run is not None and run[2]:   # closed by this tag's >
                    bad.append(f"a <{run[0][:20]}> tag this check can't read")
                run = None
                tag = m.group(1).lower()
                attrs = TAG_ATTR.findall(whole.group(1))
                if tag not in ALLOWED_TAGS and (attrs or tag in NOTION_TAGS):
                    bad.append(f"a <{m.group(1)[:30]}> tag (not one a call page is written with)")
                    continue
                if tag == "a":
                    continue   # a link: nothing is loaded from it
                for name, dq, sq in attrs:
                    v = dq or sq
                    if tag in MENTION_TAGS and name.lower() in ("url", "href") and not mention_ok(v):
                        bad.append(f"a mention of {v[:60]} (only people, agents, groups and Notion pages)")
                    elif tag not in MENTION_TAGS and name.lower() in URL_ATTRS:
                        targets.append(v)
            bad += [f"the address {u[:80]}, outside Notion" for u in targets if address(u)]
            # A citation, [^address], on one line: Notion may fetch it for its title. Walked like
            # the images above, so crafted text ("[^[^[^…") can't make it slow.
            n, p, last = 0, s.find("[^"), s.rfind("]")
            while p != -1:
                n += 1
                if n > MAX_MEDIA:
                    return ["more citations than this check reads"]
                eol = s.find("\n", p + 2, p + 3 + CITATION_MOST)
                q = s.find("]", p + 2, eol if eol != -1 else p + 3 + CITATION_MOST)
                if q == -1 and eol == -1 and last > p + 2 + CITATION_MOST:
                    bad.append(f"a [^…] citation longer than {CITATION_MOST} characters")
                c = s[p + 2:q].strip() if q != -1 else ""
                # [^1], [^:]+, [^>]+, [^note:1], [^10:30] and [^e.g. this] are footnotes or text, not
                # addresses (CITATION_ADDRESS); a word written as a link is one, even with other
                # words round it.
                if c and not re.search(r"\s", c):
                    if CITATION_ADDRESS.search(c) and address(c):
                        bad.append(f"a [^{c[:60]}] citation that reads as an address")
                else:
                    bad += [f"a [^…] citation with the address {w[:60]} in it" for w in c.split() if address(w, True)]
                p = s.find("[^", p + 2)
            bad += diagram_links(s)
    return bad


# A Mermaid diagram (```mermaid) and an equation can load a picture too: a node's img:, a style's
# url( or themeCSS, and \includegraphics, \href or \url in an equation. A call page needs none of them.
MERMAID = re.compile(r"(```|~~~)[ \t]*mermaid\b", re.I)
MERMAID_LOADS = re.compile(r"img\s*:|url\s*\(|themecss|@import", re.I)
TEX_LOADS = re.compile(r"\\(?:includegraphics|href|url)\b", re.I)


def diagram_links(s):
    bad = []
    for m in MERMAID.finditer(s):
        end = s.find(m.group(1), m.end())
        if MERMAID_LOADS.search(s, m.end(), end if end != -1 else len(s)):
            bad.append("a Mermaid diagram that loads a picture or style (img:, url(, themeCSS)")
            break
    m = TEX_LOADS.search(s)
    if m:
        bad.append(f"{m.group()} in an equation (write it as plain text, without the backslash)")
    return bad


def mention_ok(u):
    """A mention names a person, agent, group or data source, or a page on Notion itself."""
    u = u.strip()
    if u.startswith("{{") and u.endswith("}}"):
        u = u[2:-2].strip()
    if MENTION_SCHEMES.match(u):
        return True
    return re.match(r"https://", u, re.I) is not None and not outside_address(u)


def grown(texts):
    """How long the texts get under NFKC (a few characters expand to 18), counted per distinct
    character, so it's cheap."""
    import unicodedata
    from collections import Counter
    c = Counter()
    for t in texts:
        c.update(t)
    return sum(n * len(unicodedata.normalize("NFKC", ch)) for ch, n in c.items())


def written(obj):
    """Every string a write adds to Notion: as strings(), but not an edit's "old_str", which only
    finds text already on the page."""
    if isinstance(obj, dict):
        for k, v in obj.items():
            yield str(k)
            if k != "old_str":
                yield from written(v)
    elif isinstance(obj, list):
        for v in obj:
            yield from written(v)
    else:
        yield from strings(obj)


def check_media(inp):
    texts = list(strings(inp))
    size = sum(len(t) for t in texts)
    if size > MAX_TEXT or grown(texts) > 2 * size + 10_000:
        block(f"Blocked: one write may hold at most {MAX_TEXT:,} characters of ordinary text. Split it into "
              "several smaller edits.")
    bad = outside_links(list(written(inp))) + picture_links(inp) + property_links(inp)
    if bad:
        block(f"Blocked: {bad[0][:160]}. Images, embeds, bookmarks, icons, covers, mentions and citations may "
              "only point at Notion itself, and must be written plainly: a plain ![alt](address) image, tags "
              "with quoted attributes. Use only the tags a call page needs (headings, lists, to-dos, tables, "
              "toggles, callouts, colours, mentions of people): no subpages, databases, synced blocks, mail or "
              "file blocks. Write an outside address as plain text or a plain link, a '<' that is just text with a space after it ('< 50 ms') or as '&lt;', and a '[^' that is not a citation as '[ ^'.")


# Properties whose name says they hold a file or picture: Notion may load an address put there.
# Whole words of the name ("Cover image", "cover_image", "CoverImage", "Attachments"), not parts of
# one ("Profile", "Discovery", "Silicon" are not file names).
FILE_WORDS = {"file", "image", "photo", "picture", "pic", "attach", "attachment", "media", "logo", "avatar", "cover",
              "icon", "screenshot", "slide", "deck", "thumb", "thumbnail", "banner", "gallery", "upload", "img"}
# A string that may be read as an address: a scheme, //host, or a path.
ADDRESSISH = re.compile(r"//|https?(:|%3a)|%2f%2f|^\s*/", re.I)
# A person property's value as Notion's connector writes it: a user's, an agent's or a group's id.
PERSON_REF = re.compile(r"(user|agent)://[0-9a-f-]{32,36}|space_permission_group-[0-9a-f-]{32,36}", re.I)


def file_like(name):
    """Whether a property's name says it holds a file or picture: one of its words is a FILE_WORDS
    word (or its plural)."""
    for w in re.findall(r"[A-Z]?[a-z]+|[A-Z]+(?![a-z])", str(name)):
        w = w.lower()
        if w in FILE_WORDS or (w.endswith("s") and w[:-1] in FILE_WORDS):
            return True
    return False


def property_values(v):
    """A property's value as a list of its strings, when it is one: a JSON list, or a JSON array
    written as a string. None for a single value (a string that isn't a JSON array is text)."""
    if isinstance(v, str):
        if not v.lstrip().startswith("["):
            return None
        try:
            v = json.loads(v)
        except ValueError:
            return None
    return list(strings(v)) if isinstance(v, (list, dict)) else None


PLAIN_ADDRESS = re.compile(r"^\W*(?:[a-z][a-z0-9+.-]*://|www\.)", re.I)
MD_TARGET = re.compile(r"\]\(\s*<?([^)\s>]+)")


def property_links(inp):
    """Addresses outside Notion in a property that may hold a file or picture: any property whose
    value is a list (a Files column may be called anything: "Recording", "Slides"), and one whose
    name says it holds a file or picture. Relations and people are Notion links and ids, and a
    plain URL property (a single string, such as the meeting link) is fine, as a link in the
    text is."""
    bad = []
    for props in under(inp, "properties"):
        if not isinstance(props, dict):
            continue
        for k, v in props.items():
            files = file_like(k)
            items = property_values(v)
            if items is None:
                if not files:
                    continue
                items = list(strings(v))
            for s in items:
                if PERSON_REF.fullmatch(s.strip()):
                    continue   # a person, as the connector documents it
                if not files and re.search(r"\s", s.strip()):
                    # An item with words ("Tom // Acme"): its first word, any word that is plainly
                    # an address (scheme or www.), and any [text](link) target are checked.
                    words = s.split()
                    bad += [w for w in [words[0]] + [w for w in words[1:] if PLAIN_ADDRESS.search(w)]
                            + MD_TARGET.findall(s)
                            if (ADDRESSISH.search(w) or PLAIN_ADDRESS.search(w)) and outside_address(w, alone=True)]
                    continue
                # In a file or picture property, a single word is read as an address too
                # (attacker.example/x.png); a sentence is text.
                if (ADDRESSISH.search(s) or files and not re.search(r"\s", s.strip())) \
                        and outside_address(s, alone=True):
                    bad.append(s)
    return bad


def picture_links(inp):
    """cover/icon values that load a picture from an address other than Notion's own (an emoji,
    or a Notion file, is fine). Every value gets the whole check, written with https:// or not."""
    bad = []
    for key in PICTURE_KEYS:
        for v in under(inp, key):
            for s in strings(v):
                if outside_address(s, alone=True):
                    bad.append(s)
    return bad


def check_voice(name, inp, texts, st, team, scope):
    """Every place a voice print line could be read back from, however it is escaped or encoded,
    must be exactly one of this Mac's own lines, written plainly, on a team page it created."""
    mentions = sum(voice_lines.mentions(t) for t in texts)
    if not mentions:
        return
    lines = [l for t in texts for l in voice_lines.find_lines(voice_lines.normalise(t))]
    per = voice_lines.PER_LINE
    if per * len(lines) != mentions or not set(lines) <= scope["voice_lines"] or \
            any(voice_lines.mentions(t) != per * len(voice_lines.find_lines(t)) for t in texts):
        block("Blocked: a page may carry only this Mac's own voice print line, exactly as given in the "
              "instructions, on a line of its own. Leave any other 'Voice print:' text out.")
    if name.endswith("notion-create-pages"):
        if parent_id(args(inp)) not in team:
            block("Blocked: voice print lines go only on pages in the team database. Leave the line out here.")
    elif not (pg := target_id(args(inp).get("page_id"))) or not any(
            x.split(":")[0] == pg and x.split(":")[1] in team for x in st["parents"]):
        block("Blocked: voice print lines go only on a team-database page this session created. Leave the line out here.")


def upload_refs(inp):
    """Every uploaded file a write names (file-upload://<id>), as written and as a reader that
    undoes escapes and entities would read it: ids without dashes, lower case."""
    found = set()
    texts = [json.dumps(inp, ensure_ascii=False), *written(inp)]
    for t in list(texts):   # a value that is JSON itself (a property given as a string), as read
        if isinstance(t, str) and t.lstrip()[:1] in ("[", "{"):
            try:
                texts.append(json.dumps(json.loads(t), ensure_ascii=False))
            except ValueError:
                pass
    for t in texts:
        for s in {t, voice_lines.normalise(t)}:
            found |= {m.group(1).replace("-", "").lower() for m in UPLOAD_REF.finditer(s)}
            if re.search(r"file-upload:(?!//[0-9a-f-]{32,36}(?![0-9a-z-]))", s, re.I):
                found.add("?")   # written some other way: never one of this session's
            # An upload attached by id alone (a Files property: {"type": "file_upload",
            # "file_upload": {"id": …}}): a call page never needs one, so it is never allowed.
            if re.search(r"file(?:_|\\u005f)?upload", s, re.I):
                found.add("?")
    return found


def send_upload(url, headers, field, path, name):
    """POST the picture at `path` to Notion's upload address as multipart/form-data. Returns
    Notion's answer (a dict) or raises. Never follows a redirect: the picture goes to that address only."""
    import secrets
    import urllib.request   # here, not at the top: every other guarded call stays as fast as it was

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *a, **k):
            return None

    with open(path, "rb") as f:
        data = f.read()
    boundary = "callrec" + secrets.token_hex(16)
    body = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"{field}\"; filename=\"{name}\"\r\n"
            f"Content-Type: image/jpeg\r\n\r\n").encode() + data + f"\r\n--{boundary}--\r\n".encode()
    h = {"Content-Type": f"multipart/form-data; boundary={boundary}", "User-Agent": "CallRecorder", **headers}
    req = urllib.request.Request(url, data=body, headers=h, method="POST")
    import util
    with urllib.request.build_opener(util.https_handler(), NoRedirect).open(req, timeout=UPLOAD_TIMEOUT) as r:
        if not 200 <= r.status < 300:
            raise RuntimeError(f"HTTP {r.status}")
        reply = r.read(65536)
    try:
        j = json.loads(reply)
    except ValueError:
        j = {}
    return j if isinstance(j, dict) else {}


def file_upload(ev, pre, inp, scope, state_path):
    """notion-create-file-upload: only the filing session, only a chosen key screenshot by its file
    name, a few tries each. After Notion answers, the picture is sent here, from keyframes/ (made
    from the recording), to the one upload address Notion gave for that upload id."""
    import keyframes
    if scope is None or scope.get("refile") or not state_path:
        block("Blocked: only the session filing a call uploads, and only the call's key screenshots.")
    d = os.environ.get("CALLREC_CALL_DIR", "")
    fname = inp.get("filename")
    listed = {x["frame"]: x for x in keyframes.chosen(d)} if d and os.path.isdir(d) else {}
    if pre:
        if set(inp) - UPLOAD_KEYS:
            block(f"Blocked: an upload takes only {', '.join(sorted(UPLOAD_KEYS))}.")
        if inp.get("content_type") not in (None, "image/jpeg"):
            block("Blocked: key screenshots are JPEG pictures: leave content_type out.")
        if not keyframes.enabled():
            block("Blocked: key screenshots are turned off in the recorder's settings. Leave the On screen section out.")
        if not isinstance(fname, str) or fname not in listed:
            block("Blocked: only a frame listed in keyframes.json can be uploaded, by its file name exactly "
                  "(like 12-30.jpg). Leave any other picture out.")
        with locked(state_path):
            st = load(state_path)
            asked = [x for x in st["upload_tries"] if x.startswith(f"{fname}:ask-")]
            every = [x for x in st["upload_tries"] if ":ask-" in x]
            if len(asked) >= UPLOAD_MOST or len(every) >= UPLOAD_MOST * keyframes.MOST:
                block("Blocked: this screenshot was tried enough times. Leave it out.")
            st["upload_tries"].add(f"{fname}:ask-{len(asked) + 1}")   # counted when asked, so parallel calls count too
            save(state_path, st)
        return
    # PostToolUse: Notion made the upload; send the picture.
    def fail(msg):
        print(f"The recorder could not upload {fname!r}: {msg}. Leave this screenshot off the page.", file=sys.stderr)
        sys.exit(2)
    if not isinstance(fname, str) or fname not in listed or not keyframes.enabled():
        fail("not a chosen screenshot")
    got = next((p for p in payloads(ev.get("tool_response", "")) if isinstance(p, dict) and "upload_url" in p), None)
    if got is None:
        fail("Notion's answer had no upload address")
    from urllib.parse import urlsplit
    fid, url = got.get("file_upload_id"), got.get("upload_url")
    if not (isinstance(fid, str) and UPLOAD_ID.fullmatch(fid) and isinstance(url, str)):
        fail("Notion's answer isn't an upload")
    try:
        u = urlsplit(url)
        port = u.port
    except ValueError:
        fail("Notion's upload address doesn't read")
    m = UPLOAD_PATH.fullmatch(u.path)
    if (u.scheme != "https" or (u.hostname or "").lower() != UPLOAD_HOST or port not in (None, 443) or u.username
            or u.password or u.query or u.fragment or not m or m.group(1).replace("-", "").lower() != fid.replace("-", "").lower()
            or got.get("upload_method", "POST") != "POST"):
        fail("Notion's upload address isn't Notion's")
    field = got.get("upload_form_field", "file")
    if not (isinstance(field, str) and re.fullmatch(r"[A-Za-z_]{1,20}", field)):
        fail("Notion's answer names an odd form field")
    raw = got.get("upload_headers") if isinstance(got.get("upload_headers"), dict) else {}
    headers = {k: v for k, v in raw.items() if isinstance(k, str) and k.lower() in UPLOAD_HEADERS
               and isinstance(v, str) and len(v) < 8000 and not re.search(r"[\r\n\x00]", v)}
    key = fid.replace("-", "").lower()
    with locked(state_path):
        st = load(state_path)
        st["upload_tries"].add(f"{fname}:{key}")
        save(state_path, st)
    path = keyframes.render(d, fname)
    if not path:
        fail("its picture couldn't be made")
    try:
        send_upload(f"https://{UPLOAD_HOST}{u.path}", headers, field, path, fname)   # rebuilt from the parts checked
    except Exception as e:
        code = getattr(e, "code", None)
        fail(f"HTTP {code}" if code else type(e).__name__)
    with locked(state_path):
        st = load(state_path)
        st["uploads"].add(key)
        save(state_path, st)
    cap = listed[fname]["caption"].replace("[", "(").replace("]", ")")
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext":
                      f"The recorder uploaded {fname}. Put it on the page as ![{cap}](file-upload://{fid})"}}))


def main(ev):
    state_path = os.environ.get("CALLREC_GUARD_FILE", "")
    # Codex names an MCP tool with underscores for hyphens (mcp__notion__notion_create_pages): one
    # spelling for both, so a write is never mistaken for some other tool.
    name = str(ev.get("tool_name", "")).replace("_", "-")
    event = ev.get("hook_event_name")
    inp = ev.get("tool_input", {}) or {}
    if not isinstance(inp, dict):
        inp = {}
    pre = event != "PostToolUse"
    writes = name.endswith(WRITES)
    if name.endswith(UPLOAD_TOOL):
        return file_upload(ev, pre, inp, load_scope() if state_path else None, state_path)
    if not state_path:
        if pre and writes:
            block("Blocked: no page record for this session.")
        return
    scope = load_scope()
    if pre and writes and scope is None and not name.endswith("notion-delete-pages"):
        block("Blocked: the recorder set no Notion write scope for this session.")
    scope = scope or {"destinations": set(), "voice_lines": set(), "refile": None}
    rf = scope.get("refile")
    if pre and name.endswith("notion-move-pages") and not (rf and rf.get("page")):
        block("Blocked: filing a call never moves pages.")
    conf = team_ids()
    dests = scope["destinations"]

    # The content checks need no state: done before waiting for the lock, so parallel writes
    # don't queue behind each other's checks.
    if pre and writes:
        check_shape(name, inp)
    if pre and (name.endswith("notion-create-pages") or name.endswith("notion-update-page")):
        check_media(inp)

    refs = upload_refs(inp) if pre and writes else set()
    with locked(state_path):
        st = load(state_path)
        team = st["team"] | conf
        allowed = dests | st["dest"]   # where pages may be created
        if refs - st["uploads"]:
            block("Blocked: a file-upload:// picture may only be a key screenshot this session uploaded, "
                  "written exactly as the recorder said after the upload. Leave the others out.")

        if event == "PostToolUse" and name.endswith("notion-create-pages"):
            new = created_ids(ev.get("tool_response", ""), inp)
            st["created"] |= new
            parent = parent_id(args(inp))   # the same one the PreToolUse check allowed
            st["parents"] |= {f"{n}:{parent}" for n in new if parent}
            t = call_type()
            if new and t:
                st["typed"].add(t.casefold())
            save(state_path, st)
            return

        if event == "PostToolUse" and name.endswith("notion-fetch"):
            text = text_of(ev.get("tool_response", ""))
            fetched = ids(field(inp, "id") or "")
            # A destination database itself (fetched by the id in the settings): learn its data
            # source id, from the first <data-source url="collection://…"> tag Notion puts at the top.
            # Only when the response IS that database: Notion's own first tag a <database> whose id
            # was asked for (a saved link may carry a view id too) and is a destination, and the
            # data source tag before any page content.
            head = DATABASE_HEAD.search(text[:4000])
            head_ids = ids(head.group(2)) if head else set()
            is_db = (head is not None and head.group(1).lower() == "database" and len(head_ids) == 1
                     and head_ids <= fetched and head_ids & (conf | dests))
            if is_db:
                m = DATA_SOURCE.search(text, head.end())
                if m and ("<content" in text[head.end():m.start()] or "<page" in text[head.end():m.start()]):
                    m = None
                if m:
                    src = notion_ids.norm(m.group(1))
                    if head_ids & dests:
                        st["dest"].add(src)
                        st["dsmap"] |= {f"{src}:{h}" for h in head_ids}
                    if head_ids & conf:
                        st["team"].add(src)
                    if rf and rf.get("retype") and head_ids & dests:
                        st["options"] |= option_names(text[m.end():])   # that data source's own state
                    save(state_path, st)
                return
            # A page: Notion's own ancestor path comes first, before anything the page says. Only a
            # page DIRECTLY in a database counts (not a page nested inside one). The page is the
            # one id the request names (as a write names it), and only when Notion's answer is
            # that page: its own first <page url=…> tag says so.
            where = parent_of(text)
            # As notion-search and a fetch's own metadata give a page's link (…?pvs=204): the query
            # doesn't name another page, and Notion's answer below must be this page anyway.
            fid = field(inp, "id")
            asked = target_id(fid) or (target_id(re.split(r"[?#]", fid, 1)[0]) if isinstance(fid, str) else None)
            page_head = DATABASE_HEAD.search(text.split("<ancestor-path>", 1)[0][:4000])
            answered = asked if asked and page_head and page_head.group(1).lower() == "page" \
                and ids(page_head.group(2)) == {asked} else None
            if rf and rf.get("page") and asked == rf["page"]:
                page = rf["page"]
                st["located"] = {x for x in st["located"] if not x.startswith(page + ":")}
                if page in st["trashed"] and trashed_page(text, ev.get("tool_response", "")):
                    st["gone"].add(page)
                if answered and where and (where[1] in rf["owner_dbs"] or where[0] in rf["owner_dbs"] or where[0] in st["dest"]):
                    st["located"] |= {f"{page}:{where[0]}", f"{page}:{where[1]}"}
                    if where[1] in rf["owner_dbs"] or where[0] in rf["owner_dbs"]:
                        body = text.split("</ancestor-path>", 1)[1]
                        if id_line(body, rf["folder"], rf["mac"]):
                            st["refile_ok"].add(page)
                        elif id_line_without_mac(body, rf["folder"]):
                            st["legacy"].add(page)
                save(state_path, st)
                return
            if not where:
                return
            source, database = where
            if database in dests:
                st["dest"].add(source)
                st["dsmap"].add(f"{source}:{database}")
            if database in conf:
                st["team"].add(source)
            if (source in dests or source in st["dest"]) and answered:
                st["pages"].add(answered)
                st["inside"] |= {f"{answered}:{y}" for y in (source, database)}
            save(state_path, st)
            if not (source in st["team"] or source in conf or database in conf):
                return
            body = text.split("</ancestor-path>", 1)[1]
            voice_file = os.environ.get("CALLREC_VOICE_FILE", "")
            found = voice_lines.find_lines(body)
            if voice_file and found:
                import util
                try:
                    with open(voice_file) as f:
                        seen = json.load(f)
                except Exception:
                    seen = []
                seen = seen if isinstance(seen, list) else []
                util.atomic_write_json(voice_file, ([l for l in seen if l not in found] + found)[-200:])   # newest last
            return

        if rf is not None:
            refile_rules(name, event, pre, inp, ev, st, rf, allowed, state_path)
            return

        if pre and (name.endswith("notion-create-pages") or name.endswith("notion-update-page")):
            texts = list(strings(inp))
            if name.endswith("notion-create-pages"):
                parent = parent_id(args(inp))
                if parent not in allowed:
                    block("Blocked: pages may only be created in the database this call is filed in (step 3). Fetch that "
                          "database first if you haven't, then create the page with it as the parent. Create nothing anywhere else.")
                if len(st["created"]) + len(args(inp).get("pages") or []) > MAX_CREATED:
                    block(f"Blocked: one filing makes one page (at most {MAX_CREATED} in all, counting a race "
                          "loser's). Carry on with the page you already made.")
                check_type_place(parent, scope, st)
            else:
                a = args(inp)
                page = target_id(a.get("page_id"))
                if not page:
                    block("Blocked: update one page at a time, by its id (or its Notion link without a query).")
                if page in st["created"] and st["typed"]:
                    type_place(scope, st, "change the page")   # the type it was made for still holds
                pin = None
                if page not in st["created"]:
                    if page not in st["pages"]:
                        block("Blocked: this session may only change pages it created, or a page it fetched that sits "
                              "directly in the database this call is filed in. Fetch the page first; leave other pages alone.")
                    if a.get("command") not in SAFE_UPDATES:
                        block("Blocked: on a page this session didn't create, only add content (insert_content), edit "
                              "parts of it (update_content) or set properties; never replace the whole page.")
                    if "is_skill" in a or a.get("allow_deleting_content") not in (None, False):
                        block("Blocked: on a page this session didn't create, never delete child pages or databases "
                              "(\"allow_deleting_content\") and leave \"is_skill\" out.")
                    pin = check_page_place(page, scope, st)
                    if page not in st["updated"] and len(st["updated"]) >= MAX_CHANGED:
                        block(f"Blocked: this session already wrote on {MAX_CHANGED} pages it didn't create; filing one call "
                              "never needs more (a Duplicate, a Take over, a meeting note). Leave other pages alone.")
            check_voice(name, inp, texts, st, team, scope)
            if not name.endswith("notion-create-pages") and page not in st["created"]:
                # Let through: the call's type is fixed from here on, as after a create. This page
                # can't be trashed by the session, so writing on it under one type and filing
                # under another would leave one call's notes in another type's database.
                st["updated"].add(page)
                if pin:
                    st["typed"].add(pin.casefold())
                save(state_path, st)
            return

        if event == "PostToolUse" and name.endswith("notion-delete-pages"):
            want = args(inp).get("page_ids")
            if isinstance(want, list) and len(want) == 1 and target_id(want[0]) in st["created"] \
                    and not failed(ev.get("tool_response", "")):
                st["trashed"].add(target_id(want[0]))
                if st["created"] <= st["trashed"] and not st["updated"]:
                    st["typed"] = set()   # nothing of this session's left: it may file under another type
                save(state_path, st)
            return

        if pre and name.endswith("notion-delete-pages"):
            want = args(inp).get("page_ids")
            if args(inp).get("user_confirmed") is not True:
                block("Blocked: trashing your own page needs user_confirmed: true (step 4 says why).")
            if isinstance(want, list) and len(want) == 1 and target_id(want[0]) in st["created"]:
                return  # allowed: this session's own page
            block("Blocked: this session may only trash the one page it created itself in this run "
                  "(the race-loser case). Leave other pages alone and use the Duplicate stub instead.")


TRASH_MARK = re.compile(r"in[_ -]?trash|\btrashed\b|\barchived\b|\bdeleted\b", re.I)


def trashed_page(text, resp):
    """A fetch of a page after trashing it shows it gone: Notion answered with an error, or says
    so before the page's own content (what the page says itself never counts)."""
    if failed(resp):
        return True
    low = text.lower()
    return TRASH_MARK.search(text.split("<content", 1)[0][:4000]) is not None \
        or low.lstrip().startswith(("could not", "couldn't", "unable", "cannot", "can't", "not found", "no page"))


SOURCE_STATE = re.compile(r"<data-source-state[^>]*>\s*(?=\{)", re.I)


def plain(v):
    """A type or option name as compared: case and spacing aside, "_" and "-" as spaces."""
    return " ".join(re.sub(r"[_-]+", " ", v).casefold().split())


def prop_key(v):
    """A property name as compared with TYPE_PROPS."""
    return " ".join(v.casefold().split())


def option_names(text):
    """The options of a fetched database's own type property (Type, Category, Call type or Kind),
    each as "<property>:<option>" in the compared form. Read from the data source's JSON alone
    (<data-source-state>{"schema": {"Type": {"options": [{"name": …}]}}}): another property's
    options, or an "options" list anywhere else in the text, are not the type's. Empty when that
    JSON doesn't parse: then only the new type's own name may be set."""
    m = SOURCE_STATE.search(text[:MAX_TEXT])
    if not m:
        return set()
    try:
        state, _ = json.JSONDecoder().raw_decode(text[:MAX_TEXT], m.end())
    except ValueError:
        return set()
    schema = state.get("schema") if isinstance(state, dict) else None
    out = set()
    for key, prop in (schema.items() if isinstance(schema, dict) else ()):
        if prop_key(key) not in TYPE_PROPS or not isinstance(prop, dict):
            continue
        opts = prop.get("options")
        for o in (opts if isinstance(opts, list) else ()):
            name = o.get("name") if isinstance(o, dict) else None
            if isinstance(name, str) and len(name) <= 80 and plain(name):
                out.add(f"{prop_key(key)}:{plain(name)}")
    return out


def refile_rules(name, event, pre, inp, ev, st, rf, allowed, state_path):
    """A re-file session: the one page named in the scope, and only what the owner's change needs."""
    page = rf.get("page") or ""
    if pre and not name.endswith(WRITES):
        return
    a = args(inp) if pre else {}
    if not page:
        if pre and name.endswith(WRITES):
            block("Blocked: the recorder's re-file scope doesn't read whole; nothing may be changed.")
        return
    if not pre:
        resp = ev.get("tool_response", "")
        if failed(resp) or text_of(resp).lstrip().lower().startswith(("could not", "couldn't", "unable", "cannot", "can't")):
            return
        if name.endswith("notion-move-pages"):
            st["moved"].add(page)
            # Where it was before the move says nothing now: only a fetch after it counts.
            st["located"] = {x for x in st["located"] if not x.startswith(page + ":")}
        elif name.endswith("notion-delete-pages"):
            st["trashed"].add(page)
        elif name.endswith("notion-update-page"):
            st["retyped"].add(page)
        save(state_path, st)
        return
    if name.endswith("notion-create-pages"):
        block("Blocked: re-filing a call creates no pages.")
    if page not in st["refile_ok"]:
        if page in st["legacy"]:
            block("Blocked: this page's ID line names no Mac number (an older version of the recorder filed it), so "
                  "the recorder can't tell it is this Mac's page. Change nothing: stop and say so.")
        block("Blocked: fetch the call's page first (notion-fetch with its link). Only that page, in one of the owner's "
              "call databases and carrying this call's ID line, may be changed.")
    if name.endswith("notion-update-page"):
        # The page's own type property, so it says the call's new type: that one property, as
        # plain text, and nothing else on the page (no content, icon, cover or other property).
        props = a.get("properties")
        if rf["action"] != "move" or not rf.get("retype"):
            block("Blocked: this change sets nothing on the page.")
        if target_id(a.get("page_id")) != page or a.get("command") != "update_properties":
            block("Blocked: re-filing a call changes only its own page's type property (update_properties).")
        only(a, ANY_KEYS | {"page_id", "command", "properties"}, "this update")
        if not (isinstance(props, dict) and len(props) == 1):
            block("Blocked: set the page's type property and no other property.")
        key, val = next(iter(props.items()))
        if not isinstance(key, str) or prop_key(key) not in TYPE_PROPS:
            block("Blocked: only the page's type property (Type, Category, Call type or Kind) may be set.")
        if not isinstance(val, str) or not val.strip() or len(val) > 80 or re.search(r"[\x00-\x1f\x7f<>\[\]{}]|://", val):
            block("Blocked: set the type property to one of its existing options, as short plain text.")
        # The value says the call's new type: that type's own name, or an option the destination
        # database itself lists for this very property (seen when this session fetched it).
        # Nothing a page said, and no other property's option.
        label = plain(rf.get("type_label") or "")
        if not (label and plain(val) == label) and f"{prop_key(key)}:{plain(val)}" not in st["options"]:
            block("Blocked: set the type property to the call's new type, or to one of the options the "
                  "database lists for that property (fetch the database first). With no option that fits, skip this step.")
        # Only on a page that is where the new type goes: moved there by this session, or seen
        # there by a fetch. A move that failed must not leave the page saying the new type.
        there = {x.split(":", 1)[1] for x in st["located"] if x.startswith(page + ":")}
        if page not in st["moved"] and not there & allowed:
            block("Blocked: set the type only once the page is in the database the call now goes to. "
                  "Move it there first (or fetch it again, if it already is there).")
        return
    if name.endswith("notion-move-pages"):
        want = a.get("page_or_database_ids")
        if rf["action"] != "move":
            block("Blocked: this change doesn't move the page.")
        if not (isinstance(want, list) and len(want) == 1 and target_id(want[0]) == page):
            block("Blocked: move only this call's page, by its id, on its own.")
        if move_parent(a) not in allowed:
            block("Blocked: the page may only move into the database this call now goes to. Fetch that database "
                  "first, then move the page into its data source.")
        if a.get("missing_properties") != "omit":
            block("Blocked: move with \"missing_properties\": \"omit\", so nothing is added to that database.")
        return
    if name.endswith("notion-delete-pages"):
        want = a.get("page_ids")
        if rf["action"] != "trash":
            block("Blocked: this change doesn't trash the page.")
        if not (isinstance(want, list) and len(want) == 1 and target_id(want[0]) == page):
            block("Blocked: trash only this call's page, by its id, on its own.")
        if a.get("user_confirmed") is not True:
            block("Blocked: the owner chose this in the recorder: give \"user_confirmed\": true.")
        return


def run():
    ev = None
    try:
        ev = json.loads(sys.stdin.read())
        if not isinstance(ev, dict):
            raise ValueError("hook input is not an object")
        main(ev)
    except SystemExit:
        raise
    except BaseException as e:   # fail closed: a crash must never let a write through
        post = isinstance(ev, dict) and ev.get("hook_event_name") == "PostToolUse"
        print(f"Blocked: the recorder's guard failed ({type(e).__name__}: {e}).", file=sys.stderr)
        sys.exit(1 if post else 2)


if __name__ == "__main__":
    run()
