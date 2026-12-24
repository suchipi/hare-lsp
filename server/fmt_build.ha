// SPDX-License-Identifier: MPL-2.0
// (c) hare-lsp authors
//
// AST -> doc builder for the comment-preserving formatter.
//
// The builders here walk a Hare subunit and emit a `doc` tree
// (server/fmt_doc.ha) that the pretty-printer then renders. Each
// wrappable construct (call args, struct fields, function signatures,
// long binary chains, …) emits a `group` whose contents fit in flat
// mode if there's room and break onto multiple lines otherwise. This
// matches the approach Prettier uses for JS / TS, adapted to Hare's
// style guide (https://harelang.org/documentation/usage/style.html):
// 80-column soft limit, tabs for indent, trailing commas when broken,
// `|` on the first line for tagged unions, double-indent for `&&` /
// `||` continuations inside `if` / `for` conditions, etc.
//
// Comment splicing: comments are popped from the cursor at every item
// boundary in a list. A comment popped inside a list emits as
// `comment_doc`, which forces the enclosing `group` into broken mode —
// so a list with a comment inside it always wraps.

use hare::ast;
use hare::ast::{binarithm_op};
use hare::unparse;
use io;
use memio;
use strings;

// Per-format-call state shared by every builder. Threaded through so
// the blank-line scan only happens once per format request, and so
// the literal-renderer can peek at source bytes (for detecting raw
// strings, which the AST otherwise throws away).
//
// `loc.start.off` and `loc.end.off` on every AST node are byte
// offsets into `data` - `analysis::parse_recover` runs
// `fixup_parse_result` to translate the lexer's native rune indices
// up front, so callers slicing `data` here can use those offsets
// directly without further conversion.
export type build_ctx = struct {
	c: *comment_cursor,
	bl: blank_lines,
	data: []u8,
};

// Builds the doc for an entire compilation subunit (a single .ha
// file), interleaving the comments from `c` at the right positions.
// `data_len` is the size of the source bytes; used as the boundary
// for trailing comments after the last decl.
//
// @param su: borrowed
// @param c: borrowed
// @param data: borrowed
export fn build_subunit_doc(
	su: *ast::subunit,
	c: *comment_cursor,
	bl: blank_lines,
	data: []u8,
) doc = {
	const data_len = len(data);
	let bc = build_ctx { c = c, bl = bl, data = data };
	let items: []doc = [];

	// Boundary for "file header" comments: the start of whichever
	// real construct comes first.
	let first_off = data_len;
	if (len(su.imports) > 0) {
		const off = su.imports[0].loc.start.off: size;
		if (off < first_off) first_off = off;
	};
	if (len(su.decls) > 0) {
		const off = su.decls[0].loc.start.off: size;
		if (off < first_off) first_off = off;
	};

	const last_header_end = push_comments_before(&items, c, first_off);

	// Preserve a blank line between the file header and the first
	// real construct if the source had one.
	match (last_header_end) {
	case void => void;
	case let end: size =>
		if (blank_between(bl, end, first_off)) {
			append(items, hardline())!;
		};
	};

	// Imports.
	for (let i = 0z; i < len(su.imports); i += 1) {
		const imp_off = su.imports[i].loc.start.off: size;
		const imp_end = su.imports[i].loc.end.off: size;
		const _ = push_comments_before(&items, c, imp_off);
		append(items, build_import_doc(&su.imports[i]))!;
		const next_imp_off = if (i + 1 < len(su.imports))
			su.imports[i + 1].loc.start.off: size
			else if (len(su.decls) > 0) su.decls[0].loc.start.off: size
			else data_len;
		flush_trailing_comments_to_eol(&items, c, next_imp_off, imp_end, data);
		append(items, hardline())!;
		if (i + 1 < len(su.imports)) {
			const next_off = su.imports[i + 1].loc.start.off: size;
			if (blank_between(bl, imp_end, next_off)) {
				append(items, hardline())!;
			};
		};
	};

	// Blank line between imports and decls.
	if (len(su.imports) > 0 && len(su.decls) > 0) {
		append(items, hardline())!;
	};

	// Decls.
	for (let i = 0z; i < len(su.decls); i += 1) {
		const decl_off = su.decls[i].loc.start.off: size;
		const _ = push_comments_before(&items, c, decl_off);
		append(items, build_decl_doc(&su.decls[i], &bc))!;
		// Flush trailing comments on the same line as the decl's
		// closing `;` BEFORE the hardline that ends this decl's
		// line - otherwise the trailing comment would be picked up
		// by the next decl's leading flush and emitted with no
		// break (since trailing-comment doc nodes intentionally
		// don't emit one), gluing it onto the next decl.
		const next_decl_off = if (i + 1 < len(su.decls))
			su.decls[i + 1].loc.start.off: size
			else data_len;
		// `decl.loc.end.off` includes any trailing-line comment
		// (the lexer's `mkloc` peeks past comments to the next
		// real token). Use the source-content end derived by
		// trimming whitespace backward from `next_decl_off`
		// instead, so the line check inside the flush picks up
		// the actual closing `;` line.
		const decl_src_end = source_content_end(data, decl_off, next_decl_off);
		flush_trailing_comments_to_eol(&items, c, next_decl_off, decl_src_end,
			data);
		append(items, hardline())!;
		if (i + 1 < len(su.decls)) {
			// Blank line between top-level decls — always emit
			// one blank to keep them visually separated, the
			// style guide groups decls together so this matches
			// idiomatic layout regardless of source spacing.
			append(items, hardline())!;
		};
	};

	// Trailing comments (after the last decl).
	const _ = push_comments_before(&items, c, data_len);

	return concat(items);
};

// Builds a doc for a run of consecutive top-level decls (used by
// range formatting). Leading comments before each decl and trailing
// comments inside fn bodies are preserved exactly as in
// build_subunit_doc, but file-header and trailing-EOF comments are
// not emitted — they're outside the range.
//
// @param su: borrowed
// @param c: borrowed
// @param data: borrowed
export fn build_decls_range_doc(
	su: *ast::subunit,
	first: size,
	last: size,
	c: *comment_cursor,
	bl: blank_lines,
	data: []u8,
) doc = {
	let bc = build_ctx { c = c, bl = bl, data = data };
	let items: []doc = [];
	for (let i = first; i <= last; i += 1) {
		const decl_off = su.decls[i].loc.start.off: size;
		const _ = push_comments_before(&items, c, decl_off);
		append(items, build_decl_doc(&su.decls[i], &bc))!;
		append(items, hardline())!;
		if (i < last) append(items, hardline())!;
	};
	return concat(items);
};

// ----- Decls --------------------------------------------------------
// @param d: borrowed
// @param bc: borrowed
export fn build_decl_doc(d: *ast::decl, bc: *build_ctx) doc = {
	let items: []doc = [];

	if (d.exported) {
		append(items, text("export "))!;
	};

	match (d.decl) {
	case let f: ast::decl_func =>
		append(items, build_decl_func(d, f, bc))!;
	case let g: ast::decl_global =>
		append(items, build_decl_global(g, bc))!;
		append(items, text(";"))!;
	case let c: ast::decl_const =>
		append(items, build_decl_const(c, bc))!;
		append(items, text(";"))!;
	case let t: ast::decl_type =>
		append(items, build_decl_type(t, bc))!;
		append(items, text(";"))!;
	case let e: ast::assert_expr =>
		append(items, build_assert_expr(&e, bc))!;
		append(items, text(";"))!;
	};

	return concat(items);
};

// @param d: borrowed
// @param bc: borrowed
fn build_decl_func(d: *ast::decl, f: ast::decl_func, bc: *build_ctx) doc = {
	let items: []doc = [];

	switch (f.attrs) {
	case ast::fndecl_attr::NONE => void;
	case ast::fndecl_attr::FINI =>
		append(items, text("@fini "))!;
	case ast::fndecl_attr::INIT =>
		append(items, text("@init "))!;
	case ast::fndecl_attr::TEST =>
		append(items, text("@test "))!;
	};

	if (len(f.symbol) != 0) {
		append(items, text(`@symbol("`))!;
		append(items, text(escape_str(f.symbol)))!;
		append(items, text(`") `))!;
	};

	append(items, text("fn "))!;
	append(items, text(render_ident(f.ident)))!;

	const proto = f.prototype.repr as ast::func_type;
	append(items, build_func_proto_doc(&proto, bc))!;

	match (f.body) {
	case null =>
		append(items, text(";"))!;
	case let body: *ast::expr =>
		append(items, text(" ="))!;
		match (body.expr) {
		case let cmp: ast::compound_expr =>
			append(items, text(" "))!;
			append(items, build_compound_body(body, &cmp, bc))!;
		case =>
			append(items, build_init_value_doc(body, bc))!;
		};
		append(items, text(";"))!;
	};
	return concat(items);
};

// @param bc: borrowed
fn build_decl_global(g: ast::decl_global, bc: *build_ctx) doc = {
	let items: []doc = [];
	if (len(g.symbol) != 0) {
		append(items, text(`@symbol("`))!;
		append(items, text(escape_str(g.symbol)))!;
		append(items, text(`") `))!;
	} else if (g.is_threadlocal) {
		append(items, text("@threadlocal "))!;
	};
	append(items, text(if (g.is_const) "const " else "let "))!;
	append(items, text(render_ident(g.ident)))!;
	match (g._type) {
	case null => void;
	case let t: *ast::_type =>
		append(items, text(": "))!;
		if (type_has_const_prefix(bc, t.loc)) {
			append(items, text("const "))!;
		};
		append(items, build_type_doc(t, bc))!;
	};
	match (g.init) {
	case null => void;
	case let e: *ast::expr =>
		append(items, text(" ="))!;
		append(items, build_init_value_doc(e, bc))!;
	};
	return concat(items);
};

// @param bc: borrowed
fn build_decl_const(c: ast::decl_const, bc: *build_ctx) doc = {
	let items: []doc = [];
	append(items, text("def "))!;
	append(items, text(render_ident(c.ident)))!;
	match (c._type) {
	case null => void;
	case let t: *ast::_type =>
		append(items, text(": "))!;
		if (type_has_const_prefix(bc, t.loc)) {
			append(items, text("const "))!;
		};
		append(items, build_type_doc(t, bc))!;
	};
	append(items, text(" ="))!;
	append(items, build_init_value_doc(c.init, bc))!;
	return concat(items);
};

// @param bc: borrowed
fn build_decl_type(t: ast::decl_type, bc: *build_ctx) doc = {
	let items: []doc = [];
	append(items, text("type "))!;
	append(items, text(render_ident(t.ident)))!;
	append(items, text(" = "))!;
	if (type_has_const_prefix(bc, t._type.loc)) {
		append(items, text("const "))!;
	};
	append(items, build_type_doc(t._type, bc))!;
	return concat(items);
};

// Emits the ` = <value>` half of a binding. For RHS expressions that
// can wrap INTERNALLY (calls, struct/array/tuple literals, match,
// switch, if-else, for, compound bodies) the value stays adjacent to
// `=` and any wrapping happens inside the value. For atomic RHSs
// (a single string literal, a plain identifier, a number) there's no
// inside to wrap, so the value is wrapped in a `group` that breaks at
// `=` if the line would overflow - that's the only handle the
// formatter has to keep the line under 80 cols.
// @param e: borrowed
// @param bc: borrowed
fn build_init_value_doc(e: *ast::expr, bc: *build_ctx) doc = {
	if (rhs_can_wrap_internally(e)) {
		let items: []doc = [];
		append(items, text(" "))!;
		append(items, build_expr_doc(e, bc))!;
		return concat(items);
	};
	let inner: []doc = [];
	append(inner, line(" "))!;
	append(inner, build_expr_doc(e, bc))!;
	let g_items: []doc = [];
	append(g_items, nest(1, concat(inner)))!;
	return group(g_items);
};

// Returns true iff the RHS expression `e` has internal break points
// (separators / softlines inside its rendering). For these, we'd
// rather wrap inside the expression than break at `=`.
// @param e: borrowed
fn rhs_can_wrap_internally(e: *ast::expr) bool = {
	match (e.expr) {
	case ast::call_expr =>
		return true;
	case ast::match_expr =>
		return true;
	case ast::switch_expr =>
		return true;
	case ast::for_expr =>
		return true;
	case ast::compound_expr =>
		return true;
	case let i: ast::if_expr =>
		return i.fbranch != null;
	case let l: ast::literal_expr =>
		match (l) {
		case ast::struct_literal =>
			return true;
		case ast::array_literal =>
			return true;
		case ast::tuple_literal =>
			return true;
		case ast::plain_literal =>
			return false;
		};
	case =>
		return false;
	};
};

// Kept for callers that still consult the predicate directly. With
// `build_init_value_doc` no longer breaking at `=`, the practical
// distinction these constructs once carried (block-introducing vs
// other) only matters for unrelated layout decisions.
// @param e: borrowed
fn rhs_introduces_own_block(e: *ast::expr) bool = {
	match (e.expr) {
	case ast::match_expr =>
		return true;
	case ast::switch_expr =>
		return true;
	case ast::for_expr =>
		return true;
	case ast::compound_expr =>
		return true;
	case let i: ast::if_expr =>
		return i.fbranch != null;
	// An `if` without an `else` branch can render flat as a
	// single line (`if (cond) value`); only when there's an
	// else branch does it span multiple lines and benefit
	// from staying glued to `=`.

	case let l: ast::literal_expr =>
		match (l) {
		case ast::struct_literal =>
			return true;
		case ast::array_literal =>
			return true;
		case ast::tuple_literal =>
			return true;
		case ast::plain_literal =>
			return false;
		};
	case =>
		return false;
	};
};

// ----- Imports ------------------------------------------------------
// @param im: borrowed
export fn build_import_doc(im: *ast::import) doc = {
	let items: []doc = [];
	append(items, text("use "))!;
	match (im.bindings) {
	case void =>
		append(items, text(render_ident(im.ident)))!;
	case let alias: ast::import_alias =>
		append(items, text(alias))!;
		append(items, text(" = "))!;
		append(items, text(render_ident(im.ident)))!;
	case let objects: ast::import_members =>
		append(items, text(render_ident(im.ident)))!;
		append(items, text("::"))!;
		append(items, build_member_list(objects))!;
	case ast::import_wildcard =>
		append(items, text(render_ident(im.ident)))!;
		append(items, text("::*"))!;
	};
	append(items, text(";"))!;
	return concat(items);
};

// @param members: borrowed
fn build_member_list(members: []str) doc = {
	let inner: []doc = [];
	append(inner, line(""))!;
	for (let i = 0z; i < len(members); i += 1) {
		append(inner, text(members[i]))!;
		if (i + 1 < len(members)) {
			append(inner, text(","))!;
			append(inner, line(" "))!;
		};
	};
	append(inner, if_broken(","))!;

	let g_items: []doc = [];
	append(g_items, text("{"))!;
	append(g_items, nest(1, concat(inner)))!;
	append(g_items, line(""))!;
	append(g_items, text("}"))!;
	return group(g_items);
};

// ----- Compound body & statements ----------------------------------
// @param body: borrowed
// @param cmp: borrowed
// @param bc: borrowed
fn build_compound_body(
	body: *ast::expr,
	cmp: *ast::compound_expr,
	bc: *build_ctx,
) doc = {
	let outer: []doc = [];
	if (cmp.label != "") {
		append(outer, text(":"))!;
		append(outer, text(cmp.label))!;
		append(outer, text(" "))!;
	};
	append(outer, text("{"))!;

	let inner: []doc = [];
	const body_end = body.loc.end.off: size;
	for (let i = 0z; i < len(cmp.exprs); i += 1) {
		const stmt = cmp.exprs[i];
		const stmt_off = stmt.loc.start.off: size;
		const stmt_end = stmt.loc.end.off: size;
		append(inner, hardline())!;
		const _ = push_comments_before(&inner, bc.c, stmt_off);
		append(inner, build_expr_doc(stmt, bc))!;
		append(inner, text(";"))!;
		// After emitting the statement and its `;`, eagerly flush
		// any trailing comments that share the statement's source
		// line. This must happen BEFORE the next iteration's
		// hardline; otherwise a trailing `// note` would land on
		// its own line below the code instead of inline with it.
		const next_stmt_off = if (i + 1 < len(cmp.exprs))
			cmp.exprs[i + 1].loc.start.off: size
			else body_end;
		flush_trailing_comments_to_eol(&inner, bc.c, next_stmt_off, stmt_end,
			bc.data);
		if (i + 1 < len(cmp.exprs)) {
			const next_off = cmp.exprs[i + 1].loc.start.off: size;
			if (blank_between(bc.bl, stmt_end, next_off)) {
				append(inner, hardline())!;
			};
		};
	};
	const _ = push_comments_before(&inner, bc.c, body_end);

	append(outer, nest(1, concat(inner)))!;
	append(outer, hardline())!;
	append(outer, text("}"))!;
	return concat(outer);
};

// Returns the end offset of the last comment popped, or void if no
// comments were popped. Callers use this to decide whether to emit a
// blank line between the leading comments and the next construct.
//
// @param items: borrowed
// @param c: borrowed
fn push_comments_before(
	items: *[]doc,
	c: *comment_cursor,
	boundary: size,
) (size | void) = {
	const cs = pop_before(c, boundary);
	if (len(cs) == 0) return;
	for (let i = 0z; i < len(cs); i += 1) {
		let cur = *items;
		// Preserve user-authored blank lines between consecutive
		// comment groups. If two adjacent popped comments are
		// more than one source line apart, emit an extra
		// `hardline()` between them so the rendered output
		// keeps the blank line. Without this, two paragraph-
		// style comment blocks would silently merge into one.
		if (i > 0 && cs[i].line > cs[i - 1].line + 1) {
			append(cur, hardline())!;
		};
		// Always emit as full-line here. Trailing comments (the
		// is_trailing flag) only stay inline when picked up by
		// `flush_trailing_comments_to_eol` immediately after the
		// owning code; once a comment lingers long enough to be
		// popped by `push_comments_before`, the code it would
		// have trailed has already been emitted (with its own
		// hardline), and there's no way to put the comment back
		// on that line. Treat it as a leading comment for the
		// next construct so it lands on a fresh line.
		append(cur, comment(cs[i].text))!;
		*items = cur;
	};
	return cs[len(cs) - 1].end_off;
};

// Flushes any pending trailing comments that fall before `boundary`
// AND share their source line with the byte offset `code_pos`.
// Called immediately after emitting a code item (a statement, decl,
// import) so a trailing `// note` lands inline with that item's
// closing `;` instead of waiting for the next iteration's leading
// `push_comments_before` - which fires AFTER a hardline and would
// therefore drop the comment onto a new line.
//
// `code_pos` is any byte offset inside (or at the end of) the
// just-emitted code; we count `\n`s from start of `data` to find its
// source line. Only comments on that exact line are popped, so a
// chain of `case ... =>; // note` lines doesn't fold every note onto
// the first line emitted.
//
// @param items: borrowed
// @param c: borrowed
// @param data: borrowed
fn flush_trailing_comments_to_eol(
	items: *[]doc,
	c: *comment_cursor,
	boundary: size,
	code_pos: size,
	data: []u8,
) void = {
	const code_line = line_of(data, code_pos);
	for (c.pos < len(c.comments)) {
		const ci = &c.comments[c.pos];
		if (!ci.is_trailing) break;
		if (ci.start_off >= boundary) break;
		if (ci.line != code_line) break;
		let cur = *items;
		append(cur, trailing_comment(ci.text))!;
		*items = cur;
		c.pos += 1;
	};
};

// Returns the byte offset of the LAST non-whitespace byte in
// `data[lo..hi)` - i.e., where the actual code content of a span
// ends, ignoring any trailing whitespace. Used to find the source
// line a decl's `;` lives on, since `decl.loc.end.off` from the
// parser points at the next decl's start (mkloc peeks past
// intervening comments). Returns `lo` if the span is all whitespace.
//
// @param data: borrowed
fn source_content_end(data: []u8, lo: size, hi: size) size = {
	let cap = if (hi > len(data)) len(data) else hi;
	let i = cap;
	for (i > lo; i -= 1) {
		const b = data[i - 1];
		if (b != ' ': u8 && b != '\t': u8 && b != '\n': u8) {
			return i - 1;
		};
	};
	return lo;
};

// Returns the 0-based line number of byte offset `pos` in `data`,
// counting `\n` bytes before it. `pos` is clamped to `len(data)`.
//
// @param data: borrowed
fn line_of(data: []u8, pos: size) size = {
	const p = if (pos > len(data)) len(data) else pos;
	let count: size = 0;
	for (let i = 0z; i < p; i += 1) {
		if (data[i] == '\n': u8) count += 1;
	};
	return count;
};

// ----- Types --------------------------------------------------------
// @param t: borrowed
// @param bc: borrowed
export fn build_type_doc(t: *ast::_type, bc: *build_ctx) doc = {
	match (t.repr) {
	case let a: ast::alias_type =>
		return text(render_ident(a));
	case let b: ast::builtin_type =>
		return text(unparse::builtin_type(b));
	case let e: ast::enum_type =>
		return build_enum_type(&e, bc);
	case let e: ast::error_type =>
		let items: []doc = [];
		append(items, text("!"))!;
		append(items, build_type_doc(e: *ast::_type, bc))!;
		return concat(items);
	case let f: ast::func_type =>
		let items: []doc = [];
		append(items, text("fn"))!;
		append(items, build_func_proto_doc(&f, bc))!;
		return concat(items);
	case let l: ast::list_type =>
		return build_list_type(&l, bc);
	case let p: ast::pointer_type =>
		let items: []doc = [];
		if (p.flags & ast::pointer_flag::NULLABLE != 0) {
			append(items, text("nullable *"))!;
		} else {
			append(items, text("*"))!;
		};
		if (type_has_const_prefix(bc, p.referent.loc)) {
			append(items, text("const "))!;
		};
		append(items, build_type_doc(p.referent, bc))!;
		return concat(items);
	case let s: ast::struct_type =>
		return build_struct_union_type(t, bc);
	case let u: ast::union_type =>
		return build_struct_union_type(t, bc);
	case let tt: ast::tagged_type =>
		return build_tagged_type(tt, bc);
	case let tt: ast::tuple_type =>
		return build_tuple_type(tt, bc);
	};
};

// @param t: borrowed
// @param bc: borrowed
fn build_func_proto_doc(t: *ast::func_type, bc: *build_ctx) doc = {
	let inner: []doc = [];
	append(inner, line(""))!;
	for (let i = 0z; i < len(t.params); i += 1) {
		const p = &t.params[i];
		if (p.name == "") {
			append(inner, text("_: "))!;
		} else {
			append(inner, text(p.name))!;
			append(inner, text(": "))!;
		};
		if (type_has_const_prefix(bc, p._type.loc)) {
			append(inner, text("const "))!;
		};
		append(inner, build_type_doc(p._type, bc))!;
		match (p.default_value) {
		case void => void;
		case let e: ast::expr =>
			append(inner, text(" = "))!;
			append(inner, build_expr_doc(&e, bc))!;
		};
		const more = i + 1 < len(t.params) || t.variadism == ast::variadism::C;
		if (more) {
			append(inner, text(","))!;
			append(inner, line(" "))!;
		};
	};
	if (t.variadism == ast::variadism::HARE) {
		append(inner, text("..."))!;
	} else if (t.variadism == ast::variadism::C) {
		append(inner, text("..."))!;
	};
	// Hare's grammar requires `)` immediately after a `...` variadic
	// marker — no trailing comma allowed. Only emit the broken-mode
	// trailing comma for plain parameter lists.
	if (len(t.params) > 0 && t.variadism == ast::variadism::NONE) {
		append(inner, if_broken(","))!;
	};

	let g_items: []doc = [];
	append(g_items, text("("))!;
	append(g_items, nest(1, concat(inner)))!;
	append(g_items, line(""))!;
	append(g_items, text(") "))!;
	if (type_has_const_prefix(bc, t.result.loc)) {
		append(g_items, text("const "))!;
	};
	append(g_items, build_type_doc(t.result, bc))!;
	return group(g_items);
};

// @param e: borrowed
// @param bc: borrowed
fn build_enum_type(e: *ast::enum_type, bc: *build_ctx) doc = {
	// Always render multi-line (one variant per line, trailing
	// comma). Per project convention enums are not collapsed onto
	// a single line even when they would fit, since editing a
	// constant set of names is easier when each lives on its own
	// line and version-control diffs touch one line per change.
	let inner: []doc = [];
	for (let i = 0z; i < len(e.values); i += 1) {
		append(inner, hardline())!;
		const v = &e.values[i];
		append(inner, text(v.name))!;
		match (v.value) {
		case null => void;
		case let ex: *ast::expr =>
			append(inner, text(" = "))!;
			append(inner, build_expr_doc(ex, bc))!;
		};
		append(inner, text(","))!;
	};

	let outer: []doc = [];
	append(outer, text("enum "))!;
	if (e.storage != ast::builtin_type::INT) {
		append(outer, text(unparse::builtin_type(e.storage)))!;
		append(outer, text(" "))!;
	};
	append(outer, text("{"))!;
	append(outer, nest(1, concat(inner)))!;
	append(outer, hardline())!;
	append(outer, text("}"))!;
	return concat(outer);
};

// @param l: borrowed
// @param bc: borrowed
fn build_list_type(l: *ast::list_type, bc: *build_ctx) doc = {
	let items: []doc = [];
	append(items, text("["))!;
	match (l.length) {
	case ast::len_slice => void;
	case ast::len_unbounded =>
		append(items, text("*"))!;
	case ast::len_contextual =>
		append(items, text("_"))!;
	case let e: *ast::expr =>
		append(items, build_expr_doc(e, bc))!;
	};
	append(items, text("]"))!;
	if (type_has_const_prefix(bc, l.members.loc)) {
		append(items, text("const "))!;
	};
	append(items, build_type_doc(l.members, bc))!;
	return concat(items);
};

// @param t: borrowed
// @param bc: borrowed
fn build_struct_union_type(t: *ast::_type, bc: *build_ctx) doc = {
	let outer: []doc = [];
	let members: []ast::struct_member = match (t.repr) {
	case let s: ast::struct_type =>
		append(outer, text("struct "))!;
		if (s.packed) {
			append(outer, text("@packed "))!;
		};
		append(outer, text("{"))!;
		yield s.members;
	case let u: ast::union_type =>
		append(outer, text("union {"))!;
		yield u: []ast::struct_member;
	case => abort();
	};

	// Softline-separated members so a tiny struct (e.g.
	// `struct { x: int, y: int }`) renders inline if it fits within
	// 80 cols. Per the Hare style guide, single-line struct uses
	// `{ field, field }` (spaces, no trailing comma); multi-line
	// uses one field per line with a required trailing comma.
	const force_break = source_opens_multiline(bc, t.loc, ['{': u8]);
	let inner: []doc = [];
	append(inner, leading_softline(force_break, " "))!;
	for (let i = 0z; i < len(members); i += 1) {
		const m = &members[i];
		// Flush comments above this field. Approximation: use the
		// field's `_type` loc as the boundary - per-field doc
		// comments live on the line(s) just before the type. The
		// struct_member AST node itself has no loc.
		const field_off = struct_member_off(m);
		if (field_off != 0z) {
			const _ = push_comments_before(&inner, bc.c, field_off);
		};
		match (m.member) {
		case let f: ast::struct_field =>
			append(inner, text(f.name))!;
			append(inner, text(": "))!;
			if (type_has_const_prefix(bc, f._type.loc)) {
				append(inner, text("const "))!;
			};
			append(inner, build_type_doc(f._type, bc))!;
		case let e: ast::struct_embedded =>
			append(inner, build_type_doc(e: *ast::_type, bc))!;
		case let a: ast::struct_alias =>
			append(inner, text(render_ident(a)))!;
		};
		if (i + 1 < len(members)) {
			append(inner, text(","))!;
			append(inner, line(" "))!;
		};
	};
	// Flush any comments that appear after the last field but
	// before the closing `}` (file-internal trailing notes).
	const struct_end = t.loc.end.off: size;
	const _ = push_comments_before(&inner, bc.c, struct_end);
	if (len(members) > 0) {
		append(inner, if_broken(","))!;
	};

	append(outer, nest(1, concat(inner)))!;
	append(outer, line(" "))!;
	append(outer, text("}"))!;
	return group(outer);
};

// Best-effort byte offset for the start of a struct/union member.
// Returns 0 for struct_alias members (the alias is a bare ident with
// no loc reachable here).
// @param m: borrowed
fn struct_member_off(m: *ast::struct_member) size = {
	match (m.member) {
	case let f: ast::struct_field =>
		return f._type.loc.start.off: size;
	case let e: ast::struct_embedded =>
		return (e: *ast::_type).loc.start.off: size;
	case ast::struct_alias =>
		return 0z;
	};
};

// @param tt: borrowed
// @param bc: borrowed
fn build_tagged_type(tt: ast::tagged_type, bc: *build_ctx) doc = {
	// Style guide: when broken, `|` stays on the FIRST line of each
	// pair (i.e. break after `|`, not before). `(A |\n\tB |\n\tC)`.
	let inner: []doc = [];
	append(inner, line(""))!;
	for (let i = 0z; i < len(tt); i += 1) {
		if (tt[i].1) {
			append(inner, text("..."))!;
		};
		append(inner, build_type_doc(tt[i].0, bc))!;
		if (i + 1 < len(tt)) {
			append(inner, text(" |"))!;
			append(inner, line(" "))!;
		};
	};

	let g_items: []doc = [];
	append(g_items, text("("))!;
	append(g_items, nest(1, concat(inner)))!;
	append(g_items, line(""))!;
	append(g_items, text(")"))!;
	return group(g_items);
};

// @param tt: borrowed
// @param bc: borrowed
fn build_tuple_type(tt: ast::tuple_type, bc: *build_ctx) doc = {
	let inner: []doc = [];
	append(inner, line(""))!;
	for (let i = 0z; i < len(tt); i += 1) {
		append(inner, build_type_doc(tt[i], bc))!;
		if (i + 1 < len(tt)) {
			append(inner, text(","))!;
			append(inner, line(" "))!;
		};
	};
	if (len(tt) > 0) {
		append(inner, if_broken(","))!;
	};

	let g_items: []doc = [];
	append(g_items, text("("))!;
	append(g_items, nest(1, concat(inner)))!;
	append(g_items, line(""))!;
	append(g_items, text(")"))!;
	return group(g_items);
};

// ----- Expressions --------------------------------------------------
// @param e: borrowed
// @param bc: borrowed
export fn build_expr_doc(e: *ast::expr, bc: *build_ctx) doc = {
	match (e.expr) {
	case let a: ast::access_expr =>
		return build_access_expr(a, bc);
	case let a: ast::align_expr =>
		let items: []doc = [];
		append(items, text("align("))!;
		append(items, build_type_doc(a, bc))!;
		append(items, text(")"))!;
		return concat(items);
	case let a: ast::alloc_expr =>
		return build_alloc_expr(&a, bc);
	case let a: ast::append_expr =>
		return build_append_insert(e, bc);
	case let a: ast::assert_expr =>
		return build_assert_expr(&a, bc);
	case let a: ast::assign_expr =>
		return build_assign_expr(&a, bc);
	case let b: ast::binarithm_expr =>
		return build_binarithm_expr(&b, bc, 0u);
	case let b: ast::binding_expr =>
		return build_binding_expr(&b, bc, "=");
	case let br: ast::break_expr =>
		return build_break_yield("break", &br, bc);
	case let c: ast::call_expr =>
		return build_call_expr(&c, bc);
	case let c: ast::cast_expr =>
		return build_cast_expr(&c, bc);
	case let l: ast::literal_expr =>
		return build_literal_expr(l, e.loc, bc);
	case let c: ast::continue_expr =>
		if (c == "") return text("continue");
		let items: []doc = [];
		append(items, text("continue :"))!;
		append(items, text(c))!;
		return concat(items);
	case let d: ast::defer_expr =>
		let items: []doc = [];
		append(items, text("defer "))!;
		append(items, build_expr_doc(d, bc))!;
		return concat(items);
	case let d: ast::delete_expr =>
		let items: []doc = [];
		if (d.is_static) append(items, text("static "))!;
		append(items, text("delete("))!;
		append(items, build_expr_doc(d.object, bc))!;
		append(items, text(")"))!;
		return concat(items);
	case let f: ast::for_expr =>
		return build_for_expr(&f, bc);
	case let f: ast::free_expr =>
		let items: []doc = [];
		append(items, text("free("))!;
		append(items, build_expr_doc(f, bc))!;
		append(items, text(")"))!;
		return concat(items);
	case let ea: ast::error_assert_expr =>
		let items: []doc = [];
		const needs_parens = !is_postfix(ea);
		if (needs_parens) append(items, text("("))!;
		append(items, build_expr_doc(ea, bc))!;
		if (needs_parens) append(items, text(")"))!;
		append(items, text("!"))!;
		return concat(items);
	case let i: ast::if_expr =>
		return build_if_expr(&i, bc);
	case let ie: ast::insert_expr =>
		return build_append_insert(e, bc);
	case let cmp: ast::compound_expr =>
		return build_compound_body(e, &cmp, bc);
	case let m: ast::match_expr =>
		return build_match_expr(&m, e.loc, bc);
	case let l: ast::len_expr =>
		let items: []doc = [];
		append(items, text("len("))!;
		append(items, build_expr_doc(l, bc))!;
		append(items, text(")"))!;
		return concat(items);
	case let s: ast::size_expr =>
		let items: []doc = [];
		append(items, text("size("))!;
		append(items, build_type_doc(s, bc))!;
		append(items, text(")"))!;
		return concat(items);
	case let o: ast::offset_expr =>
		let items: []doc = [];
		append(items, text("offset("))!;
		append(items, build_expr_doc(o, bc))!;
		append(items, text(")"))!;
		return concat(items);
	case let p: ast::propagate_expr =>
		let items: []doc = [];
		const needs_parens = !is_postfix(p);
		if (needs_parens) append(items, text("("))!;
		append(items, build_expr_doc(p, bc))!;
		if (needs_parens) append(items, text(")"))!;
		append(items, text("?"))!;
		return concat(items);
	case let r: ast::return_expr =>
		match (r) {
		case null =>
			return text("return");
		case let inner: *ast::expr =>
			let items: []doc = [];
			append(items, text("return "))!;
			append(items, build_expr_doc(inner, bc))!;
			return concat(items);
		};
	case let s: ast::slice_expr =>
		return build_slice_expr(&s, bc);
	case let s: ast::switch_expr =>
		return build_switch_expr(&s, e.loc, bc);
	case let u: ast::unarithm_expr =>
		return build_unarithm_expr(&u, bc);
	case ast::undefined_expr =>
		return text("@undefined");
	case let v: ast::variadic_expr =>
		return build_variadic_expr(v, bc);
	case let y: ast::yield_expr =>
		return build_break_yield("yield", &y, bc);
	};
};

// @param a: borrowed
// @param bc: borrowed
fn build_access_expr(a: ast::access_expr, bc: *build_ctx) doc = {
	match (a) {
	case let id: ast::access_identifier =>
		return text(render_ident(id));
	case let ix: ast::access_index =>
		let items: []doc = [];
		const np = !is_postfix(ix.object);
		if (np) append(items, text("("))!;
		append(items, build_expr_doc(ix.object, bc))!;
		if (np) append(items, text(")"))!;
		append(items, text("["))!;
		append(items, build_expr_doc(ix.index, bc))!;
		append(items, text("]"))!;
		return concat(items);
	case let fi: ast::access_field =>
		let items: []doc = [];
		const np = !is_postfix(fi.object);
		if (np) append(items, text("("))!;
		append(items, build_expr_doc(fi.object, bc))!;
		if (np) append(items, text(")"))!;
		append(items, text("."))!;
		append(items, text(fi.field))!;
		return concat(items);
	case let tp: ast::access_tuple =>
		let items: []doc = [];
		const np = !is_postfix(tp.object);
		if (np) append(items, text("("))!;
		append(items, build_expr_doc(tp.object, bc))!;
		if (np) append(items, text(")"))!;
		append(items, text("."))!;
		append(items, build_expr_doc(tp.value, bc))!;
		return concat(items);
	};
};

// @param a: borrowed
// @param bc: borrowed
fn build_alloc_expr(a: *ast::alloc_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	append(items, text("alloc("))!;
	append(items, build_expr_doc(a.init, bc))!;
	match (a.capacity) {
	case null =>
		if (a.form == ast::alloc_form::COPY) {
			append(items, text("..."))!;
		};
	case let e: *ast::expr =>
		append(items, text(", "))!;
		append(items, build_expr_doc(e, bc))!;
	};
	append(items, text(")"))!;
	return concat(items);
};

// @param e: borrowed
// @param bc: borrowed
fn build_append_insert(e: *ast::expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	const inner: *ast::append_expr = match (e.expr) {
	case let a: ast::append_expr =>
		if (a.is_static) append(items, text("static "))!;
		append(items, text("append"))!;
		yield &a;
	case let a: ast::insert_expr =>
		if (a.is_static) append(items, text("static "))!;
		append(items, text("insert"))!;
		yield &a;
	case => abort();
	};
	append(items, text("("))!;
	append(items, build_expr_doc(inner.object, bc))!;
	append(items, text(", "))!;
	append(items, build_expr_doc(inner.value, bc))!;
	if (inner.variadic) {
		append(items, text("..."))!;
	};
	match (inner.length) {
	case null => void;
	case let l: *ast::expr =>
		append(items, text(", "))!;
		append(items, build_expr_doc(l, bc))!;
	};
	append(items, text(")"))!;
	return concat(items);
};

// @param a: borrowed
// @param bc: borrowed
fn build_assert_expr(a: *ast::assert_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	if (a.is_static) append(items, text("static "))!;

	let opener: str = "abort(";
	let arg_count: size = 0;
	match (a.cond) {
	case *ast::expr =>
		opener = "assert(";
		arg_count += 1;
	case null => void;
	};
	match (a.message) {
	case *ast::expr =>
		arg_count += 1;
	case null => void;
	};

	let inner: []doc = [];
	append(inner, line(""))!;
	match (a.cond) {
	case let c: *ast::expr =>
		append(inner, build_expr_doc(c, bc))!;
	case null => void;
	};
	match (a.message) {
	case let m: *ast::expr =>
		match (a.cond) {
		case let c: *ast::expr =>
			append(inner, text(","))!;
			append(inner, line(" "))!;
		case null => void;
		};
		append(inner, build_expr_doc(m, bc))!;
	case null => void;
	};
	// Note: Hare's grammar for `assert(cond, message)` and
	// `abort(message)` does NOT accept a trailing comma after the
	// last argument, even when the call is broken across lines —
	// unlike regular function calls. Don't emit `if_broken(",")`
	// here.
	let g_items: []doc = [];
	append(g_items, text(opener))!;
	append(g_items, nest(1, concat(inner)))!;
	append(g_items, line(""))!;
	append(g_items, text(")"))!;
	append(items, group(g_items))!;
	_ = arg_count;
	return concat(items);
};

// @param a: borrowed
// @param bc: borrowed
fn build_assign_expr(a: *ast::assign_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	match (a.object) {
	case null =>
		append(items, text("_"))!;
	case let e: *ast::expr =>
		append(items, build_expr_doc(e, bc))!;
	};
	const op_str = match (a.op) {
	case void =>
		yield "=";
	case let op: binarithm_op =>
		yield assign_op_str(op);
	};
	append(items, text(" "))!;
	append(items, text(op_str))!;
	append(items, build_init_value_doc(a.value, bc))!;
	return concat(items);
};

fn assign_op_str(op: binarithm_op) str = {
	switch (op) {
	case binarithm_op::BAND =>
		return "&=";
	case binarithm_op::LAND =>
		return "&&=";
	case binarithm_op::BOR =>
		return "|=";
	case binarithm_op::LOR =>
		return "||=";
	case binarithm_op::DIV =>
		return "/=";
	case binarithm_op::LSHIFT =>
		return "<<=";
	case binarithm_op::MINUS =>
		return "-=";
	case binarithm_op::MODULO =>
		return "%=";
	case binarithm_op::PLUS =>
		return "+=";
	case binarithm_op::RSHIFT =>
		return ">>=";
	case binarithm_op::TIMES =>
		return "*=";
	case binarithm_op::BXOR =>
		return "^=";
	case binarithm_op::LXOR =>
		return "^^=";
	case => abort("non-assignable op");
	};
};

fn binarithm_op_str(op: binarithm_op) str = {
	switch (op) {
	case binarithm_op::BAND =>
		return "&";
	case binarithm_op::BOR =>
		return "|";
	case binarithm_op::DIV =>
		return "/";
	case binarithm_op::GT =>
		return ">";
	case binarithm_op::GTEQ =>
		return ">=";
	case binarithm_op::LAND =>
		return "&&";
	case binarithm_op::LEQUAL =>
		return "==";
	case binarithm_op::LESS =>
		return "<";
	case binarithm_op::LESSEQ =>
		return "<=";
	case binarithm_op::LOR =>
		return "||";
	case binarithm_op::LSHIFT =>
		return "<<";
	case binarithm_op::LXOR =>
		return "^^";
	case binarithm_op::MINUS =>
		return "-";
	case binarithm_op::MODULO =>
		return "%";
	case binarithm_op::NEQUAL =>
		return "!=";
	case binarithm_op::PLUS =>
		return "+";
	case binarithm_op::RSHIFT =>
		return ">>";
	case binarithm_op::TIMES =>
		return "*";
	case binarithm_op::BXOR =>
		return "^";
	};
};

fn binprec(op: binarithm_op) uint = {
	switch (op) {
	case binarithm_op::DIV, binarithm_op::MODULO, binarithm_op::TIMES =>
		return 10;
	case binarithm_op::MINUS, binarithm_op::PLUS =>
		return 9;
	case binarithm_op::LSHIFT, binarithm_op::RSHIFT =>
		return 8;
	case binarithm_op::BAND =>
		return 7;
	case binarithm_op::BXOR =>
		return 6;
	case binarithm_op::BOR =>
		return 5;
	case binarithm_op::GT,
	binarithm_op::GTEQ,
	binarithm_op::LESS,
	binarithm_op::LESSEQ =>
		return 4;
	case binarithm_op::LEQUAL, binarithm_op::NEQUAL =>
		return 3;
	case binarithm_op::LAND =>
		return 2;
	case binarithm_op::LXOR =>
		return 1;
	case binarithm_op::LOR =>
		return 0;
	};
};

// True when `op` is not associative — i.e. the right operand at the
// same precedence level needs its own parens to preserve semantics.
// `a - (b - 1)` is NOT the same as `a - b - 1` (which parses as
// `(a - b) - 1`), so dropping the inner parens silently changes the
// computation. The same holds for `/`, `%`, `<<`, `>>`. Addition,
// multiplication, bitwise AND/OR/XOR, and the boolean operators are
// associative under integer arithmetic (including unsigned wraparound)
// and stay safe to flatten.
fn binop_is_left_assoc_only(op: binarithm_op) bool = {
	switch (op) {
	case binarithm_op::MINUS,
	binarithm_op::DIV,
	binarithm_op::MODULO,
	binarithm_op::LSHIFT,
	binarithm_op::RSHIFT =>
		return true;
	case =>
		return false;
	};
};

// Flattens the left-associative chain of binary operators that all
// share precedence `prec` into flat operand / operator lists, in
// source (left-to-right) order. The AST nests `a || b || c` as
// `(a || b) || c`, so we walk the left spine and collect each operand
// and operator. `&&` / `||` / `^^` are associative, so a same-
// precedence chain flattens with no added parens.
//
// @param b: borrowed
// @param operands: borrowed
// @param ops: borrowed
fn collect_binop_chain(
	b: *ast::binarithm_expr,
	prec: uint,
	operands: *[]*ast::expr,
	ops: *[]binarithm_op,
) void = {
	match (b.lvalue.expr) {
	case let lb: ast::binarithm_expr =>
		if (binprec(lb.op) == prec) {
			collect_binop_chain(&lb, prec, operands, ops);
		} else {
			let o = *operands;
			append(o, b.lvalue)!;
			*operands = o;
		};
	case =>
		let o = *operands;
		append(o, b.lvalue)!;
		*operands = o;
	};
	let os = *ops;
	append(os, b.op)!;
	*ops = os;
	let o = *operands;
	append(o, b.rvalue)!;
	*operands = o;
};

// Builds the greedy-fill doc for a flattened logical-operator chain.
// `operands` has exactly one more entry than `ops`. The first operand
// renders alone; every later operand carries its preceding operator
// (`ops[k - 1]`) as a prefix, so when the fill breaks the operator
// lands at the START of the continuation line (Hare style).
//
// @param operands: borrowed
// @param ops: borrowed
// @param bc: borrowed
fn build_binop_fill(
	operands: []*ast::expr,
	ops: []binarithm_op,
	bc: *build_ctx,
	prec: uint,
) doc = {
	let fill_items: []doc = [];
	for (let k = 0z; k < len(operands); k += 1) {
		let piece: []doc = [];
		if (k > 0) {
			append(piece, text(binarithm_op_str(ops[k - 1])))!;
			append(piece, text(" "))!;
		};
		append(piece, build_binexpr_operand(operands[k], bc, prec))!;
		append(fill_items, concat(piece))!;
		if (k + 1 < len(operands)) {
			append(fill_items, line(" "))!;
		};
	};
	return fill(fill_items);
};

// @param b: borrowed
// @param bc: borrowed
fn build_binarithm_expr(
	b: *ast::binarithm_expr,
	bc: *build_ctx,
	parent_prec: uint,
) doc = {
	const prec = binprec(b.op);
	const need_outer_parens = prec < parent_prec;

	// Only the lowest-precedence operators (`&&`, `||`, `^^`) get a
	// soft break point; arithmetic, shift, and comparison operators
	// stay on one line, since wrapping a `len(id) >\n\t0` mid-
	// comparison is uglier than letting the line run a few cols past
	// 80. Logical chains commonly span lines (e.g.
	// `if (a && b\n\t\t&& c && d)`) so they keep their soft break.
	//
	// A same-precedence logical chain is flattened into one `fill`
	// rather than the nested `group`s the AST shape would produce.
	// With nested groups the OUTERMOST group breaks first and each
	// enclosing level contributes exactly one more operand per line,
	// so a long chain staircases one-operand-per-line after the first
	// break. A flat fill instead keeps packing operands onto each line
	// until the column limit, then breaks - matching the style guide
	// ("keep filling each line until reaching the column limit before
	// breaking onto a new line"). The Hare style guide also places the
	// operator at the START of the continuation line, so each operand
	// after the first carries its preceding operator as a prefix; a
	// break lands before the operator.
	if (prec <= binprec_lor()) {
		let operands: []*ast::expr = [];
		defer free(operands);
		let ops: []binarithm_op = [];
		defer free(ops);
		collect_binop_chain(b, prec, &operands, &ops);
		const chain = build_binop_fill(operands, ops, bc, prec);
		if (!need_outer_parens) return chain;
		let wrapped: []doc = [];
		append(wrapped, text("("))!;
		append(wrapped, chain)!;
		append(wrapped, text(")"))!;
		return concat(wrapped);
	};

	// Arithmetic / shift / comparison operators stay on one line.
	// Right child of a non-associative op (e.g. `a - (b - 1)`) must
	// keep its own parens even at equal precedence; bumping the
	// effective parent precedence by one forces the inner
	// `build_binarithm_expr` to wrap.
	let items: []doc = [];
	if (need_outer_parens) append(items, text("("))!;
	const rvalue_parent_prec = if (binop_is_left_assoc_only(
				b.op)) prec + 1u else prec;
	append(items, build_binexpr_operand(b.lvalue, bc, prec))!;
	append(items, text(" "))!;
	append(items, text(binarithm_op_str(b.op)))!;
	append(items, text(" "))!;
	append(items, build_binexpr_operand(b.rvalue, bc, rvalue_parent_prec))!;
	if (need_outer_parens) append(items, text(")"))!;
	return concat(items);
};

// The precedence of `&&` (the lowest non-logical-XOR boolean).
// Anything at this precedence or below gets a soft-break inside
// `build_binarithm_expr`; everything above stays on one line.
fn binprec_lor() uint = 2;

// @param e: borrowed
// @param bc: borrowed
fn build_binexpr_operand(
	e: *ast::expr,
	bc: *build_ctx,
	parent_prec: uint,
) doc = {
	match (e.expr) {
	case let b: ast::binarithm_expr =>
		return build_binarithm_expr(&b, bc, parent_prec);
	case =>
		const needs_parens = !is_cast(e);
		if (!needs_parens) return build_expr_doc(e, bc);
		let items: []doc = [];
		append(items, text("("))!;
		append(items, build_expr_doc(e, bc))!;
		append(items, text(")"))!;
		return concat(items);
	};
};

// @param b: borrowed
// @param bc: borrowed
// @param op: borrowed
fn build_binding_expr(b: *ast::binding_expr, bc: *build_ctx, op: str) doc = {
	let items: []doc = [];
	if (b.is_static) append(items, text("static "))!;
	switch (b.kind) {
	case ast::binding_kind::DEF =>
		append(items, text("def "))!;
	case ast::binding_kind::CONST =>
		append(items, text("const "))!;
	case ast::binding_kind::LET =>
		append(items, text("let "))!;
	};
	for (let i = 0z; i < len(b.bindings); i += 1) {
		const bi = b.bindings[i];
		switch (len(bi.names)) {
		case 0 =>
			append(items, text("_"))!;
		case 1 =>
			append(items, text(bi.names[0].0))!;
		case =>
			append(items, text("("))!;
			for (let j = 0z; j < len(bi.names); j += 1) {
				const n = bi.names[j];
				append(items, text(if (n.0 == "") "_" else n.0))!;
				if (j + 1 < len(bi.names)) {
					append(items, text(", "))!;
				};
			};
			append(items, text(")"))!;
		};
		match (bi._type) {
		case let t: *ast::_type =>
			append(items, text(": "))!;
			if (type_has_const_prefix(bc, t.loc)) {
				append(items, text("const "))!;
			};
			append(items, build_type_doc(t, bc))!;
		case null => void;
		};
		append(items, text(" "))!;
		append(items, text(op))!;
		if (op == "=") {
			append(items, build_init_value_doc(bi.init, bc))!;
		} else {
			append(items, text(" "))!;
			append(items, build_expr_doc(bi.init, bc))!;
		};
		if (i + 1 < len(b.bindings)) {
			append(items, text(", "))!;
		};
	};
	return concat(items);
};

// @param keyword: borrowed
// @param by: borrowed
// @param bc: borrowed
fn build_break_yield(
	keyword: str,
	by: *ast::break_yield,
	bc: *build_ctx,
) doc = {
	let items: []doc = [];
	append(items, text(keyword))!;
	if (by.label != "") {
		append(items, text(" :"))!;
		append(items, text(by.label))!;
	};
	match (by.value) {
	case null => void;
	case let v: *ast::expr =>
		if (by.label != "") {
			append(items, text(","))!;
		};
		append(items, text(" "))!;
		append(items, build_expr_doc(v, bc))!;
	};
	return concat(items);
};

// @param c: borrowed
// @param bc: borrowed
fn build_call_expr(c: *ast::call_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	const np = !is_postfix(c.lvalue);
	if (np) append(items, text("("))!;
	append(items, build_expr_doc(c.lvalue, bc))!;
	if (np) append(items, text(")"))!;

	if (len(c.args) == 0 && !c.variadic) {
		append(items, text("()"))!;
		return concat(items);
	};

	// Pack arguments into fill mode so when the call doesn't fit
	// on a single line, args wrap greedily - as many per line as
	// fit at indent + 1 - rather than being forced one-per-line or
	// breaking at a fixed point. Matches the style guide's first
	// code block (`fn(arg1, arg2, arg3,\n\targ4, arg5)`).
	//
	// Variadic spreads (`fn(a, b, args...)`) glue the trailing
	// `...` directly onto the last argument with no space and no
	// leading comma, so the last arg + `...` are folded into a
	// single fill content item.
	let fill_items: []doc = [];
	for (let i = 0z; i < len(c.args); i += 1) {
		let arg_pieces: []doc = [];
		append(arg_pieces, build_expr_doc(c.args[i], bc))!;
		const is_last = i + 1 == len(c.args);
		if (is_last && c.variadic) {
			append(arg_pieces, text("..."))!;
		} else if (!is_last) {
			append(arg_pieces, text(","))!;
		};
		append(fill_items, concat(arg_pieces))!;
		if (!is_last) {
			append(fill_items, line(" "))!;
		};
	};

	// Fill the args directly inside `( ... )` with `(` adjacent to
	// the first arg. The trailing `)` is wrapped in a `group` with
	// a leading softline so it stays glued to the last arg when
	// that line still has room (for the trailing tail like `?;`),
	// but moves to its own line when the last arg + `)` + tail
	// would overflow. This gives the compact wrap from the style
	// guide's first code block by default, with the longer
	// `(\n\t...\n)` form as a fallback only when needed.
	let close_group: []doc = [];
	append(close_group, line(""))!;
	append(close_group, text(")"))!;
	append(items, text("("))!;
	append(items, nest(1, fill(fill_items)))!;
	append(items, group(close_group))!;
	return concat(items);
};

// @param c: borrowed
// @param bc: borrowed
fn build_cast_expr(c: *ast::cast_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	const np = !is_cast(c.value);
	if (np) append(items, text("("))!;
	append(items, build_expr_doc(c.value, bc))!;
	if (np) append(items, text(")"))!;
	switch (c.kind) {
	case ast::cast_kind::CAST =>
		append(items, text(": "))!;
	case ast::cast_kind::ASSERTION =>
		append(items, text(" as "))!;
	case ast::cast_kind::TEST =>
		append(items, text(" is "))!;
	};
	if (type_has_const_prefix(bc, c._type.loc)) {
		append(items, text("const "))!;
	};
	append(items, build_type_doc(c._type, bc))!;
	return concat(items);
};

// @param f: borrowed
// @param bc: borrowed
fn build_for_expr(f: *ast::for_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	append(items, text("for "))!;
	if (f.label != "") {
		append(items, text(":"))!;
		append(items, text(f.label))!;
		append(items, text(" "))!;
	};
	append(items, text("("))!;

	const op = switch (f.kind) {
	case ast::for_kind::ACCUMULATOR =>
		yield "=";
	case ast::for_kind::EACH_VALUE =>
		yield "..";
	case ast::for_kind::EACH_POINTER =>
		yield "&..";
	case ast::for_kind::ITERATOR =>
		yield "=>";
	};

	if (f.kind == ast::for_kind::ACCUMULATOR) {
		// `for (init; cond; afterthought)` - the `;`-separated clauses
		// become a `fill` so a header too long for one line breaks at
		// the `;` boundaries and packs as many clauses per line as fit,
		// instead of breaking inside a clause (e.g. at a binding's `=`).
		// `nest(2, ...)` double-indents any wrapped continuation: the
		// loop body opens a block at indent + 1, so the style guide
		// requires the continuation at indent + 2 to stay visually
		// distinct from it. A header that fits emits flat, leaving the
		// nest a no-op.
		append(items, nest(2, build_for_predicate(f, op, bc)))!;
	} else {
		// Each / iterator loops have a single binding clause and no
		// `;` separators, so there's nothing to fill.
		match (f.bindings) {
		case let b: *ast::expr =>
			const be = b.expr as ast::binding_expr;
			append(items, build_binding_expr(&be, bc, op))!;
		case null => void;
		};
	};
	append(items, text(") "))!;
	append(items, build_expr_doc(f.body, bc))!;
	match (f.else_branch) {
	case let e: *ast::expr =>
		append(items, text(" else "))!;
		append(items, build_expr_doc(e, bc))!;
	case => void;
	};
	return concat(items);
};

// Builds the `fill` of `;`-separated clauses for an accumulator
// `for (init; cond; afterthought)` header. Each clause keeps its
// trailing `;` glued on (style guide: a `;` in a for predicate is
// followed by a space or a newline) and the separators are softlines,
// so the renderer packs clauses greedily and only breaks at the clause
// boundaries. `init` and `afterthought` are optional; `cond` is always
// present in an accumulator loop.
//
// @param f: borrowed
// @param op: borrowed
// @param bc: borrowed
fn build_for_predicate(f: *ast::for_expr, op: str, bc: *build_ctx) doc = {
	const has_after = match (f.afterthought) {
	case null =>
		yield false;
	case *ast::expr =>
		yield true;
	};

	let fill_items: []doc = [];

	// init clause (optional), with its `;` glued on and a separator.
	match (f.bindings) {
	case let b: *ast::expr =>
		const be = b.expr as ast::binding_expr;
		let piece: []doc = [];
		append(piece, build_binding_expr(&be, bc, op))!;
		append(piece, text(";"))!;
		append(fill_items, concat(piece))!;
		append(fill_items, line(" "))!;
	case null => void;
	};

	// cond clause - gets a trailing `;` only when an afterthought
	// follows it.
	let cpiece: []doc = [];
	append(cpiece, build_expr_doc(f.cond as *ast::expr, bc))!;
	if (has_after) {
		append(cpiece, text(";"))!;
	};
	append(fill_items, concat(cpiece))!;

	// afterthought clause (optional).
	match (f.afterthought) {
	case let e: *ast::expr =>
		append(fill_items, line(" "))!;
		append(fill_items, build_expr_doc(e, bc))!;
	case null => void;
	};

	return fill(fill_items);
};

// @param i: borrowed
// @param bc: borrowed
fn build_if_expr(i: *ast::if_expr, bc: *build_ctx) doc = {
	// `if (cond) tbranch else fbranch` - fits flat as one line, or
	// breaks to:
	//
	//     if (cond)
	//             tbranch
	//     else
	//             fbranch
	//
	// else-if chains are FLATTENED into one group so the outer
	// fit-or-break decision applies to every branch in the chain;
	// without that, a long chain like `if (a) X else if (b) Y else
	// if (c) Z else W` could break only the outer `if`'s body and
	// leave the rest mashed onto one line. Compound `{ ... }`
	// branches always inline with the keyword, since the compound
	// itself wraps its contents.
	let body_inner: []doc = [];
	append_if_chain_branches(&body_inner, i, bc, false);
	let items: []doc = [];
	append(items, text("if ("))!;
	// Per the Hare style guide: "If the following line would be
	// indented due to the introduction of a new block, the
	// continuation line MUST be indented twice to visually
	// distinguish it from the block." The if's body is at indent +
	// 1, so any wrapped continuation of the cond goes at indent +
	// 2. `nest(2, ...)` only affects line breaks inside the cond
	// (e.g. a long `&&` chain that wraps); a single-line cond
	// emits flat at the surrounding indent and the nest is a no-op.
	append(items, nest(2, build_expr_doc(i.cond, bc)))!;
	append(items, text(")"))!;
	append(items, group(body_inner))!;
	return concat(items);
};

// Recursively appends an if-else-if chain's branches to `out`.
// Walks each `else if` link, appending `tbranch`, then `else if (cond)`
// (or `else`), then the next branch, all into the SAME `out` slice
// so they share one group. Each branch's body is wrapped in its own
// `group` so it stays inline with `(cond)` if there's room
// (`if (a) X`), but moves to its own line indented once if not
// (`if (a)\n\tX`). The chain itself goes multiline when ANY branch
// has to wrap. `prev_compound` is unused now but kept for future
// spacing decisions.
//
// @param out: borrowed
// @param i: borrowed
// @param bc: borrowed
fn append_if_chain_branches(
	out: *[]doc,
	i: *ast::if_expr,
	bc: *build_ctx,
	prev_compound: bool,
) void = {
	const tbranch_compound = i.tbranch.expr is ast::compound_expr;

	let cur = *out;
	if (tbranch_compound) {
		append(cur, text(" "))!;
		append(cur, build_expr_doc(i.tbranch, bc))!;
	} else {
		// Per-branch group: tries `(cond) body` flat, else
		// `(cond)\n\tbody` with the body on its own line at
		// indent + 1.
		let body_g: []doc = [];
		append(body_g, line(" "))!;
		append(body_g, build_expr_doc(i.tbranch, bc))!;
		let g_items: []doc = [];
		append(g_items, nest(1, concat(body_g)))!;
		append(cur, group(g_items))!;
	};
	*out = cur;

	match (i.fbranch) {
	case null => void;
	case let e: *ast::expr =>
		let cur = *out;
		if (tbranch_compound) {
			append(cur, text(" else"))!;
		} else {
			// Wrap `line(" ") + "else"` in a `nest(1, ...)`
			// so the line break itself emits at indent + 1,
			// not the outer indent. Without the nest, the
			// continuation `else if`s would land at column 0.
			let pre: []doc = [];
			append(pre, line(" "))!;
			append(pre, text("else"))!;
			append(cur, nest(1, concat(pre)))!;
		};
		*out = cur;
		match (e.expr) {
		case let nested: ast::if_expr =>
			// `else if (cond)`: glue the nested cond to this
			// branch's `else` so the chain reads as one
			// statement. Then recurse with the nested if's
			// own branches.
			let cur = *out;
			append(cur, text(" if ("))!;
			append(cur, build_expr_doc(nested.cond, bc))!;
			append(cur, text(")"))!;
			*out = cur;
			append_if_chain_branches(out, &nested, bc, tbranch_compound);
		case =>
			const else_compound = e.expr is ast::compound_expr;
			let cur = *out;
			if (else_compound) {
				append(cur, text(" "))!;
				append(cur, build_expr_doc(e, bc))!;
			} else {
				// Same per-branch grouping as the tbranch
				// path above so `else big_body;` can wrap
				// to its own indented line when too long.
				let body_g: []doc = [];
				append(body_g, line(" "))!;
				append(body_g, build_expr_doc(e, bc))!;
				let g_items: []doc = [];
				append(g_items, nest(1, concat(body_g)))!;
				append(cur, group(g_items))!;
			};
			*out = cur;
		};
	};
};

// @param m: borrowed
// @param bc: borrowed
fn build_match_expr(
	m: *ast::match_expr,
	loc: ast::location,
	bc: *build_ctx,
) doc = {
	let outer: []doc = [];
	append(outer, text("match "))!;
	if (m.label != "") {
		append(outer, text(":"))!;
		append(outer, text(m.label))!;
		append(outer, text(" "))!;
	};
	append(outer, text("("))!;
	append(outer, build_expr_doc(m.value, bc))!;
	append(outer, text(") {"))!;

	let inner: []doc = [];
	for (let i = 0z; i < len(m.cases); i += 1) {
		append(inner, hardline())!;
		const cs = &m.cases[i];
		append(inner, text("case"))!;
		if (len(cs.name.0) > 0) {
			append(inner, text(" let "))!;
			append(inner, text(cs.name.0))!;
		};
		match (cs._type) {
		case let t: *ast::_type =>
			if (len(cs.name.0) > 0) {
				append(inner, text(":"))!;
			};
			append(inner, text(" "))!;
			if (type_has_const_prefix(bc, t.loc)) {
				append(inner, text("const "))!;
			};
			append(inner, build_type_doc(t, bc))!;
		case null => void;
		};
		append(inner, text(" =>"))!;
		append(inner, build_case_exprs(cs.exprs, bc))!;
		// Flush any trailing comments inside this case body (e.g.
		// `case => abort(); // unreachable`) before moving on.
		// Boundary is the next case's start, or - for the last
		// case - the byte before the closing `}`.
		const boundary = if (i + 1 < len(m.cases))
			case_boundary_match(&m.cases[i + 1])
			else loc.end.off: size;
		const _ = push_comments_before(&inner, bc.c, boundary);
	};

	// Per the Hare style guide, `case` labels align with the `match`
	// keyword's column - they are NOT nested inside the braces. The
	// case bodies (after `=>`) get indented one level deeper, which
	// `build_case_exprs` handles via its own `nest(1, ...)` wrapper.
	append(outer, concat(inner))!;
	append(outer, hardline())!;
	append(outer, text("}"))!;
	return concat(outer);
};

// Best-effort byte offset for the start of a match case. The match
// case AST has no loc of its own, so we approximate using the first
// available child loc - the binding type, then the first body expr.
// Returns 0 (no flush) when nothing usable is reachable.
//
// @param cs: borrowed
fn case_boundary_match(cs: *ast::match_case) size = {
	match (cs._type) {
	case let t: *ast::_type =>
		return t.loc.start.off: size;
	case null => void;
	};
	if (len(cs.exprs) > 0) return cs.exprs[0].loc.start.off: size;
	return 0z;
};

// @param s: borrowed
// @param bc: borrowed
fn build_switch_expr(
	s: *ast::switch_expr,
	loc: ast::location,
	bc: *build_ctx,
) doc = {
	let outer: []doc = [];
	append(outer, text("switch "))!;
	if (s.label != "") {
		append(outer, text(":"))!;
		append(outer, text(s.label))!;
		append(outer, text(" "))!;
	};
	append(outer, text("("))!;
	append(outer, build_expr_doc(s.value, bc))!;
	append(outer, text(") {"))!;

	let inner: []doc = [];
	for (let i = 0z; i < len(s.cases); i += 1) {
		append(inner, hardline())!;
		const cs = &s.cases[i];
		append(inner, text("case"))!;
		if (len(cs.options) == 0) {
			append(inner, text(" =>"))!;
		} else {
			let opts: []doc = [];
			append(opts, text(" "))!;
			for (let j = 0z; j < len(cs.options); j += 1) {
				append(opts, build_expr_doc(cs.options[j], bc))!;
				if (j + 1 < len(cs.options)) {
					append(opts, text(","))!;
					append(opts, line(" "))!;
				};
			};
			append(opts, text(" =>"))!;
			append(inner, group(opts))!;
		};
		append(inner, build_case_exprs(cs.exprs, bc))!;
		// See the matching comment in `build_match_expr`. Flush
		// trailing case-body comments (e.g. `case => abort(); //
		// unreachable`) at each case boundary or before `}`.
		const boundary = if (i + 1 < len(s.cases))
			case_boundary_switch(&s.cases[i + 1])
			else loc.end.off: size;
		const _ = push_comments_before(&inner, bc.c, boundary);
	};

	// `case` labels align with the `switch` keyword's column - see
	// the matching comment in `build_match_expr`.
	append(outer, concat(inner))!;
	append(outer, hardline())!;
	append(outer, text("}"))!;
	return concat(outer);
};

// @param cs: borrowed
fn case_boundary_switch(cs: *ast::switch_case) size = {
	if (len(cs.options) > 0) return cs.options[0].loc.start.off: size;
	if (len(cs.exprs) > 0) return cs.exprs[0].loc.start.off: size;
	return 0z;
};

// @param exprs: borrowed
// @param bc: borrowed
fn build_case_exprs(exprs: []*ast::expr, bc: *build_ctx) doc = {
	// Special case: a single `void;` or `abort(...)` stays inline
	// after `=>`, matching the style guide / unparse behavior.
	if (len(exprs) == 1) {
		match (exprs[0].expr) {
		case let e: ast::assert_expr =>
			if (e.cond == null) {
				let items: []doc = [];
				append(items, text(" "))!;
				append(items, build_assert_expr(&e, bc))!;
				append(items, text(";"))!;
				return concat(items);
			};
		case let p: ast::plain_literal =>
			if (p.storage == ast::builtin_type::VOID) {
				return text(" void;");
			};
		case => void;
		};
	};
	let inner: []doc = [];
	for (let i = 0z; i < len(exprs); i += 1) {
		append(inner, hardline())!;
		// Flush comments that live BEFORE this case-body
		// expression in the source. Without this, a comment
		// like `case X =>\n\t// note\n\tbody;` would leave the
		// `// note` in the cursor and it would be re-emitted at
		// the next match boundary - past the closing `}`,
		// detached from the code it documents.
		const _ = push_comments_before(&inner, bc.c, exprs[i].loc.start.off: size);
		append(inner, build_expr_doc(exprs[i], bc))!;
		append(inner, text(";"))!;
		const next_off = if (i + 1 < len(exprs)) exprs[i + 1].loc.start.off: size
			else ~0z;
		flush_trailing_comments_to_eol(&inner, bc.c, next_off,
			exprs[i].loc.end.off: size, bc.data);
	};
	return nest(1, concat(inner));
};

// @param u: borrowed
// @param bc: borrowed
fn build_unarithm_expr(u: *ast::unarithm_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	const op_str = switch (u.op) {
	case ast::unarithm_op::ADDR =>
		yield "&";
	case ast::unarithm_op::BNOT =>
		yield "~";
	case ast::unarithm_op::DEREF =>
		yield "*";
	case ast::unarithm_op::LNOT =>
		yield "!";
	case ast::unarithm_op::MINUS =>
		yield "-";
	};
	append(items, text(op_str))!;
	const needs_parens = match (u.operand.expr) {
	case let inner: ast::unarithm_expr =>
		yield u.op == ast::unarithm_op::ADDR && inner.op == u.op;
	case =>
		yield !is_unary(u.operand);
	};
	if (needs_parens) append(items, text("("))!;
	append(items, build_expr_doc(u.operand, bc))!;
	if (needs_parens) append(items, text(")"))!;
	return concat(items);
};

// @param s: borrowed
// @param bc: borrowed
fn build_slice_expr(s: *ast::slice_expr, bc: *build_ctx) doc = {
	let items: []doc = [];
	const np = !is_postfix(s.object);
	if (np) append(items, text("("))!;
	append(items, build_expr_doc(s.object, bc))!;
	if (np) append(items, text(")"))!;
	append(items, text("["))!;
	match (s.start) {
	case null => void;
	case let e: *ast::expr =>
		append(items, build_expr_doc(e, bc))!;
	};
	append(items, text(".."))!;
	match (s.end) {
	case null => void;
	case let e: *ast::expr =>
		append(items, build_expr_doc(e, bc))!;
	};
	append(items, text("]"))!;
	return concat(items);
};

// @param v: borrowed
// @param bc: borrowed
fn build_variadic_expr(v: ast::variadic_expr, bc: *build_ctx) doc = {
	match (v) {
	case ast::vastart_expr =>
		return text("vastart()");
	case let va: ast::vaarg_expr =>
		let items: []doc = [];
		append(items, text("vaarg("))!;
		append(items, build_expr_doc(va.ap, bc))!;
		append(items, text(", "))!;
		append(items, build_type_doc(va._type, bc))!;
		append(items, text(")"))!;
		return concat(items);
	case let ve: ast::vaend_expr =>
		let items: []doc = [];
		append(items, text("vaend("))!;
		append(items, build_expr_doc(ve, bc))!;
		append(items, text(")"))!;
		return concat(items);
	};
};

// @param l: borrowed
// @param bc: borrowed
fn build_literal_expr(
	l: ast::literal_expr,
	loc: ast::location,
	bc: *build_ctx,
) doc = {
	// For literals we can't easily reproduce upstream's escape /
	// formatting code without copying it, so render via unparse and
	// wrap as flat text. Inner expressions inside array / struct /
	// tuple literals could in principle wrap, but for v0 leaving
	// them flat keeps behavior parity.
	//
	// The hare::ast AST throws away whether a string literal was
	// originally written as a backtick raw string or a quoted
	// string. To preserve fidelity (raw strings can contain
	// newlines and characters that would need escaping in quoted
	// form, blowing up line lengths), we peek at the source bytes
	// at the literal's location to recover the lexical form.
	match (l) {
	case let p: ast::plain_literal =>
		if (p.storage == ast::builtin_type::STR) {
			// For STRING literals, prefer the verbatim source text over
			// upstream's `unparse` rendering. The upstream renderer
			// only escapes `\` and `"` — not `\r`, `\n`, `\t`, etc. —
			// so a literal containing escape sequences round-trips
			// through `unparse` as raw bytes inside `"..."`, breaking
			// any file that uses things like "\r\n". This also
			// preserves the original lexical form: backtick raw
			// strings stay as raw strings, adjacent concatenated
			// literals stay concatenated, etc.
			match (verbatim_string_at(bc, loc)) {
			case let s: str =>
				return text(s);
			case void => void;
			};
		};
		if (is_numeric_or_rune_storage(p.storage)) {
			// Numeric and rune literals: preserve the user's chosen
			// base, digit grouping, suffix, and escape form. `unparse`
			// would normalize 0x80 -> 128, 0o755 -> 493, 1_000_000 ->
			// 1000000, etc.
			match (verbatim_token_at(bc, loc)) {
			case let s: str =>
				return text(s);
			case void => void;
			};
		};
		return text(render_literal(l));
	case let a: ast::array_literal =>
		return build_array_literal(&a, loc, bc);
	case let s: ast::struct_literal =>
		return build_struct_literal(&s, loc, bc);
	case let t: ast::tuple_literal =>
		return build_tuple_literal(t, loc, bc);
	};
};

// Returns true iff the source bytes immediately before `loc.start`
// are the keyword `const ` (ignoring intervening whitespace). Used
// to recover the `const` modifier on return types — `hare::parse`
// consumes the keyword but throws it away (see hare/parse/type.ha
// `_type`, which calls `try(lexer, ltok::CONST)?;` and never stores
// the result).
//
// @param bc: borrowed
fn type_has_const_prefix(bc: *build_ctx, loc: ast::location) bool = {
	const start = loc.start.off: size;
	if (start < 6) return false;
	// Walk backwards through whitespace to find the previous non-
	// whitespace byte run.
	let i = start;
	for (i > 0; i -= 1) {
		const b = bc.data[i - 1];
		if (b != ' ': u8 && b != '\t': u8 && b != '\n': u8) break;
	};
	if (i < 5) return false;
	const candidate = bc.data[i - 5..i];
	if (candidate[0] != 'c': u8) return false;
	if (candidate[1] != 'o': u8) return false;
	if (candidate[2] != 'n': u8) return false;
	if (candidate[3] != 's': u8) return false;
	if (candidate[4] != 't': u8) return false;
	// Make sure `const` is its own token — preceding char must be
	// whitespace, `(`, `,`, or `=`. Otherwise we'd match identifiers
	// like `xconst`.
	if (i == 5) return true;
	const before = bc.data[i - 6];
	return before == ' ': u8 || before == '\t': u8 || before == '\n': u8
	|| before == '(': u8 || before == ',': u8 || before == '=': u8;
};

// Returns the verbatim source text of a string literal at `loc`,
// preserving the lexical form (backtick raw-string vs `"..."` quoted,
// adjacent concatenated segments) and any escape sequences exactly
// as the user wrote them. Returns void if the location doesn't
// actually point at a string literal start (defensive guard against
// AST/source desynchronization).
//
// Hare's string lexer concatenates ADJACENT string literals
// (e.g. `"foo" "bar"` becomes a single token), so the byte range
// [start, end] may span MULTIPLE delimited segments. We walk the
// entire span and capture every segment verbatim along with the
// whitespace between them.
// @param bc: borrowed
fn verbatim_string_at(bc: *build_ctx, loc: ast::location) (str | void) = {
	const data = bc.data;
	const start = loc.start.off: size;
	// loc.end.off is the byte offset of the LAST byte of the literal
	// (inclusive); +1 turns it into an exclusive end suitable for
	// slicing.
	const end = loc.end.off: size + 1;
	if (start >= len(data) || end > len(data) || end <= start) {
		return;
	};
	const first = data[start];
	if (first != '`': u8 && first != '"': u8) return;
	// Walk to end of first segment.
	let close = end_first_string_segment(data, start);
	if (close >= len(data)) return;
	// If end loc only covers this one segment, return just it.
	if (close + 1 >= end) {
		return strings::dup(strings::fromutf8(data[start..close + 1])!)!;
	};
	// Concatenated strings — extend through every adjacent segment
	// the AST's loc.end covers.
	let final_close = close;
	let i = close + 1;
	for (i < end) {
		for (
				i < end
				&& (data[i] == ' ': u8 || data[i] == '\t': u8 || data[i] == '\n': u8);
				i += 1) void;
		if (i >= end) break;
		const delim = data[i];
		if (delim != '`': u8 && delim != '"': u8) break;
		const nclose = end_first_string_segment(data, i);
		if (nclose >= end) break;
		final_close = nclose;
		i = nclose + 1;
	};
	return strings::dup(strings::fromutf8(data[start..final_close + 1])!)!;
};

// Returns true if `s` is a builtin storage type whose source form
// carries information `hare::unparse` would lose - integer base
// (0x/0o/0b), digit grouping (1_000), explicit suffix (100u8), float
// representation (1.0 vs 1.0f64), or rune escape form ('\n' vs '\x0a').
fn is_numeric_or_rune_storage(s: ast::builtin_type) bool = {
	switch (s) {
	case ast::builtin_type::INT,
	ast::builtin_type::I8,
	ast::builtin_type::I16,
	ast::builtin_type::I32,
	ast::builtin_type::I64,
	ast::builtin_type::SIZE,
	ast::builtin_type::UINT,
	ast::builtin_type::U8,
	ast::builtin_type::U16,
	ast::builtin_type::U32,
	ast::builtin_type::U64,
	ast::builtin_type::UINTPTR,
	ast::builtin_type::F32,
	ast::builtin_type::F64,
	ast::builtin_type::RUNE,
	ast::builtin_type::ICONST,
	ast::builtin_type::FCONST,
	ast::builtin_type::RCONST =>
		return true;
	// Untyped (suffix-less) integer / float / rune literals
	// land here; they're the common case (`0x80`, `1.5`,
	// `'a'` all parse as the *CONST variant unless an
	// explicit suffix or context-required type narrows them).

	case =>
		return false;
	};
};

// Returns true if the source bytes between the opening delimiter
// (`{`, `[`, or `(`) at or after `loc.start.off` and the first
// non-whitespace byte after it contain a `\n`. Mirrors prettier's
// "magic newline" heuristic: if the user wrote the container's
// opening brace on its own line, treat that as an explicit request
// to keep the container expanded across multiple lines even when
// the contents would fit inline.
//
// `open_chars` is the set of byte values that count as the opening
// delimiter (e.g. `['{': u8]` for struct literals). The scan starts
// at `loc.start.off` and walks forward until one of those bytes is
// found; everything before is treated as the type alias / keyword
// prefix. Returns false if no opening delimiter is found within
// `loc`'s range or if the next non-whitespace byte after it is
// reached without seeing a `\n`.
// @param bc: borrowed
// @param open_chars: borrowed
fn source_opens_multiline(
	bc: *build_ctx,
	loc: ast::location,
	open_chars: []u8,
) bool = {
	const data = bc.data;
	const start = loc.start.off: size;
	const end = loc.end.off: size + 1;
	if (start >= len(data) || end > len(data) || end <= start) {
		return false;
	};
	let i = start;
	for (i < end) {
		const b = data[i];
		let is_open = false;
		for (let j = 0z; j < len(open_chars); j += 1) {
			if (b == open_chars[j]) {
				is_open = true;
				break;
			};
		};
		if (is_open) break;
		i += 1;
	};
	if (i >= end) return false;
	i += 1;
	for (i < end) {
		const b = data[i];
		if (b == '\n': u8) return true;
		if (b != ' ': u8 && b != '\t': u8) return false;
		i += 1;
	};
	return false;
};

// Returns the verbatim source bytes covered by `loc`, or void if the
// loc is out of range. Used for non-string literals (numbers, runes)
// where we want to preserve the user's chosen lexical form rather
// than re-emit through `hare::unparse`.
//
// `loc.end.off` is reported INCLUSIVELY for some node kinds (a const
// init at `... = 1;` has start=end pointing at `1`) and EXCLUSIVELY
// for others (a switch case option `case 1 =>` has end one byte
// past the `1`). To avoid pulling stray trailing whitespace into the
// captured token in the latter case, trim any trailing space/tab/
// newline before returning - numbers and runes never legitimately
// end in whitespace.
// @param bc: borrowed
fn verbatim_token_at(bc: *build_ctx, loc: ast::location) (str | void) = {
	const data = bc.data;
	const start = loc.start.off: size;
	let end = loc.end.off: size + 1;
	if (start >= len(data) || end > len(data) || end <= start) return;
	for (end > start + 1) {
		const b = data[end - 1];
		if (b != ' ': u8 && b != '\t': u8 && b != '\n': u8) break;
		end -= 1;
	};
	return strings::dup(strings::fromutf8(data[start..end])!)!;
};

// Given a byte offset of the opening delimiter of a string literal
// (` or "), returns the offset of the matching closing delimiter.
// Quoted strings honor `\\` escape sequences; raw strings don't.
// Returns `len(data)` if the literal is unterminated (which would
// mean the source is malformed; should not happen on parse-clean
// input).
// @param data: borrowed
fn end_first_string_segment(data: []u8, start: size) size = {
	const delim = data[start];
	let i = start + 1;
	for (i < len(data) && data[i] != delim; i += 1) {
		if (delim == '"': u8 && data[i] == '\\': u8 && i + 1 < len(data)) {
			i += 1;
		};
	};
	return i;
};

// @param a: borrowed
// @param bc: borrowed
fn build_array_literal(
	a: *ast::array_literal,
	loc: ast::location,
	bc: *build_ctx,
) doc = {
	const force_break = source_opens_multiline(bc, loc, ['[': u8]);
	const lit_end = loc.end.off: size;
	let inner: []doc = [];
	append(inner, leading_softline(force_break, ""))!;
	for (let i = 0z; i < len(a.values); i += 1) {
		// In multi-line mode, surface any leading full-line comments
		// that the user wrote between this item and the previous one
		// (or between the opening `[` and the first item).
		if (force_break) {
			const _ = push_comments_before(&inner, bc.c,
				a.values[i].loc.start.off: size);
		};
		append(inner, build_expr_doc(a.values[i], bc))!;
		if (i + 1 < len(a.values)) {
			append(inner, text(","))!;
		} else if (!a.expand) {
			// Trailing comma in broken layout — emit BEFORE flushing
			// trailing comments so a `// note` on the last item still
			// lands inline with `<item>,` instead of after `]`.
			append(inner, if_broken(","))!;
		};
		// Flush any trailing comment that shares this item's source
		// line (e.g. `"x", // first`). Without this the comment leaks
		// out past the closing `]`.
		if (force_break) {
			const next_off = if (i + 1 < len(a.values))
				a.values[i + 1].loc.start.off: size
				else lit_end;
			flush_trailing_comments_to_eol(&inner, bc.c, next_off,
				a.values[i].loc.end.off: size, bc.data);
		};
		if (i + 1 < len(a.values)) {
			append(inner, line(" "))!;
		};
	};
	if (a.expand) {
		append(inner, text("..."))!;
	};

	let g_items: []doc = [];
	append(g_items, text("["))!;
	append(g_items, nest(1, concat(inner)))!;
	append(g_items, line(""))!;
	append(g_items, text("]"))!;
	return group(g_items);
};

// @param t: borrowed
// @param bc: borrowed
fn build_tuple_literal(
	t: ast::tuple_literal,
	loc: ast::location,
	bc: *build_ctx,
) doc = {
	const force_break = source_opens_multiline(bc, loc, ['(': u8]);
	const lit_end = loc.end.off: size;
	let inner: []doc = [];
	append(inner, leading_softline(force_break, ""))!;
	for (let i = 0z; i < len(t); i += 1) {
		if (force_break) {
			const _ = push_comments_before(&inner, bc.c, t[i].loc.start.off: size);
		};
		append(inner, build_expr_doc(t[i], bc))!;
		if (i + 1 < len(t)) {
			append(inner, text(","))!;
		} else {
			append(inner, if_broken(","))!;
		};
		if (force_break) {
			const next_off = if (i + 1 < len(t)) t[i + 1].loc.start.off: size
				else lit_end;
			flush_trailing_comments_to_eol(&inner, bc.c, next_off,
				t[i].loc.end.off: size, bc.data);
		};
		if (i + 1 < len(t)) {
			append(inner, line(" "))!;
		};
	};

	let g_items: []doc = [];
	append(g_items, text("("))!;
	append(g_items, nest(1, concat(inner)))!;
	append(g_items, line(""))!;
	append(g_items, text(")"))!;
	return group(g_items);
};

// Returns the leading separator inside a container body. When
// `force_break` is true (the source opened the container with a
// trailing newline after `{`/`[`/`(`), emit a `hardline()` so the
// enclosing group renders broken even if the contents would fit.
// Otherwise emit the usual softline. `flat_text` is what the softline
// renders as in flat mode (`""` for `[]`/`()` containers, `" "` for
// `{}` containers per the Hare style guide).
// @param flat_text: borrowed
fn leading_softline(force_break: bool, flat_text: str) doc = {
	if (force_break) return hardline();
	return line(flat_text);
};

// @param s: borrowed
// @param bc: borrowed
fn build_struct_literal(
	s: *ast::struct_literal,
	loc: ast::location,
	bc: *build_ctx,
) doc = {
	let outer: []doc = [];
	if (len(s.alias) > 0) {
		append(outer, text(render_ident(s.alias)))!;
	} else {
		append(outer, text("struct"))!;
	};
	append(outer, text(" {"))!;

	// Softline-separated members so a small struct literal can
	// render as `point { x = 1, y = 2 }` on a single line. The
	// trailing autofill / undefined markers (`...`, `@undefined...`)
	// stay attached to the field list with the same softline spacing.
	const force_break = source_opens_multiline(bc, loc, ['{': u8]);
	let inner: []doc = [];
	append(inner, leading_softline(force_break, " "))!;
	for (let i = 0z; i < len(s.fields); i += 1) {
		match (s.fields[i]) {
		case let v: ast::struct_value =>
			append(inner, text(v.name))!;
			match (v._type) {
			case null => void;
			case let t: *ast::_type =>
				append(inner, text(": "))!;
				if (type_has_const_prefix(bc, t.loc)) {
					append(inner, text("const "))!;
				};
				append(inner, build_type_doc(t, bc))!;
			};
			append(inner, text(" = "))!;
			append(inner, build_expr_doc(v.init, bc))!;
		case let nested: *ast::struct_literal =>
			append(inner, build_struct_literal(nested, loc, bc))!;
		// Nested literal: use the parent loc as a stand-in
		// (the AST doesn't expose a per-nested-literal loc
		// here). The magic-newline check will likely return
		// the parent's answer, which is the right default.

		};
		if (i + 1 < len(s.fields)) {
			append(inner, text(","))!;
			append(inner, line(" "))!;
		};
	};
	if (s.undefined) {
		if (len(s.fields) > 0) {
			append(inner, text(","))!;
			append(inner, line(" "))!;
		};
		append(inner, text("@undefined..."))!;
	} else if (s.autofill) {
		if (len(s.fields) > 0) {
			append(inner, text(","))!;
			append(inner, line(" "))!;
		};
		append(inner, text("..."))!;
	} else if (len(s.fields) > 0) {
		append(inner, if_broken(","))!;
	};

	append(outer, nest(1, concat(inner)))!;
	append(outer, line(" "))!;
	append(outer, text("}"))!;
	return group(outer);
};

// ----- Helpers ------------------------------------------------------
// Reuses upstream is_postfix / is_unary / is_cast semantics so we
// emit the same parenthesization unparse does.
//
// @param e: borrowed
fn is_plain(e: *ast::expr) bool = {
	match (e.expr) {
	case ast::literal_expr =>
		return true;
	case ast::access_identifier =>
		return true;
	case =>
		return false;
	};
};

// @param e: borrowed
fn is_builtin(e: *ast::expr) bool = {
	if (is_plain(e)) return true;
	match (e.expr) {
	case ast::alloc_expr =>
		return true;
	case ast::assert_expr =>
		return true;
	case ast::variadic_expr =>
		return true;
	case ast::len_expr =>
		return true;
	case ast::align_expr =>
		return true;
	case ast::size_expr =>
		return true;
	case ast::offset_expr =>
		return true;
	case ast::append_expr =>
		return true;
	case ast::insert_expr =>
		return true;
	case =>
		return false;
	};
};

// @param e: borrowed
fn is_postfix(e: *ast::expr) bool = {
	if (is_builtin(e)) return true;
	match (e.expr) {
	case ast::call_expr =>
		return true;
	case ast::access_expr =>
		return true;
	case ast::slice_expr =>
		return true;
	case ast::error_assert_expr =>
		return true;
	case ast::propagate_expr =>
		return true;
	case =>
		return false;
	};
};

// @param e: borrowed
fn is_unary(e: *ast::expr) bool = {
	if (is_postfix(e)) return true;
	match (e.expr) {
	case ast::compound_expr =>
		return true;
	case ast::match_expr =>
		return true;
	case ast::switch_expr =>
		return true;
	case ast::unarithm_expr =>
		return true;
	case =>
		return false;
	};
};

// @param e: borrowed
fn is_cast(e: *ast::expr) bool = {
	return is_unary(e) || e.expr is ast::cast_expr;
};

// Renders a literal (plain / struct) via unparse for the bits whose
// formatting we don't want to re-derive (number suffixes, escape
// sequences, …). The result is always a single line.
// @param l: borrowed
fn render_literal(l: ast::literal_expr) str = {
	let buf = memio::dynamic();
	defer match (io::close(&buf)) {
	case => void;
	};
	const wrapper = ast::expr { loc = ast::location { ... }, expr = l };
	match (unparse::expr(&buf, &unparse::syn_nowrap, &wrapper)) {
	case size => void;
	case =>
		return strings::dup("<unparse error>")!;
	};
	return strings::dup(memio::string(&buf)!)!;
};

// Renders an ident as `a::b::c`. Memory: caller must NOT free; the
// returned string is owned by the doc tree and freed with the doc.
// @param id: borrowed
fn render_ident(id: ast::ident) str = {
	if (len(id) == 0) return strings::dup("")!;
	if (len(id) == 1) return strings::dup(id[0])!;
	let parts: []str = alloc([], len(id) * 2)!;
	defer free(parts);
	for (let i = 0z; i < len(id); i += 1) {
		append(parts, id[i])!;
		if (i + 1 < len(id)) append(parts, "::")!;
	};
	return strings::concat(parts...)!;
};

// JSON-style escape for a string used inside @symbol("...").
// @param s: borrowed
fn escape_str(s: str) str = {
	const result = strings::multireplace(s, (`\`, `\\`), (`"`, `\"`))!;
	return result;
};
