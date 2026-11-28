#!/usr/bin/env python3
# AIR (Apple LLVM IR) -> Vulkan SPIR-V assembler source, general translation.
#
# Reads one or more .ll files produced from .air modules (Apple clang -x ir),
# takes the !air.vertex / !air.fragment entry metadata as the interface
# description, and translates function bodies instruction by instruction:
# arithmetic (fadd/fsub/fmul/fdiv/frem), vector ops (shufflevector ->
# OpVectorShuffle, extract/insert element/value), control flow (br, phi,
# select, icmp/fcmp), memory (getelementptr into air.buffer, load/store) and
# texture sampling (air.sample_texture_2d* -> OpImageSampleImplicitLod).
#
# Emits one SPIR-V module: Logical/GLSL450, all entries, air.buffer ->
# Uniform block (set 0 binding 0), air.texture+air.sampler ->
# CombinedImageSampler (set 0 binding 1).
#
# usage: air_to_spvasm.py out.spvasm module0.ll [module1.ll ...]
import re
import sys


# ------------------------------------------------------------------ types
class TypeTable:
    def __init__(self):
        self.decls = []
        self.names = {"void": "%void", "f32": "%f32", "bool": "%bool",
                      "u32": "%u32", "i32": "%i32",
                      "v2": "%v2", "v3": "%v3", "v4": "%v4",
                      "mat4": "%mat4"}
        self.ptr = {}

    def ensure(self, key, line):
        if key not in self.names:
            self.decls.append(line)
            self.names[key] = "%%%s" % key
        return self.names[key]

    def vec(self, n):
        return self.ensure("v%d" % n,
                           "%%v%d = OpTypeVector %%f32 %d" % (n, n))

    def mat(self, cols, rows=4):
        key = "mat%d" % cols
        if key not in self.names:
            c = self.vec(rows)
            self.decls.append("%%mat%d = OpTypeMatrix %s %d" % (cols, c, cols))
            self.names[key] = "%%mat%d" % cols
        return self.names[key]

    def struct(self, name, member_ids):
        key = "struct:" + name
        if key not in self.names:
            self.decls.append("%%%s = OpTypeStruct %s" % (name, " ".join(member_ids)))
            self.names[key] = "%%%s" % name
        return self.names[key]

    def pointer(self, storage, pointee):
        key = (storage, pointee)
        if key not in self.ptr:
            name = "%%ptr_%s_%s" % (storage.lower().replace("constant", "c"),
                                    pointee.lstrip("%"))
            self.decls.append("%s = OpTypePointer %s %s" % (name, storage, pointee))
            self.ptr[key] = name
        return self.ptr[key]

    def llvm(self, t, named=None):
        """LLVM textual type -> SPIR-V id (None if unknown)."""
        t = t.strip()
        if t.startswith("ptr addrspace("):
            m = re.match(r"ptr addrspace\((\d+)\)", t)
            sp = int(m.group(1)) if m else 0
            storage = {1: "UniformConstant", 2: "Uniform"}.get(sp, "Function")
            return self.pointer(storage, self.llvm("void"))
        if t == "ptr":
            return self.pointer("Function", self.llvm("void"))
        if t in ("float", "half"):
            return self.ensure("f32", "%f32 = OpTypeFloat 32")
        if t == "i1":
            return self.ensure("bool", "%bool = OpTypeBool")
        if t in ("i32",):
            return self.ensure("u32", "%u32 = OpTypeInt 32 0")
        if t in ("i8", "i16", "i64"):
            return self.ensure("u32", "%u32 = OpTypeInt 32 0")
        m = re.match(r"<(\d+) x float>", t)
        if m:
            return self.vec(int(m.group(1)))
        m = re.match(r"\[(\d+) x (.+)\]", t)
        if m and m.group(2).strip() == "<4 x float>" and m.group(1) == "4":
            return self.mat(4)
        if t.startswith("<{") and t.endswith("}>"):
            t = t[1:-1]
        if t.startswith("{") and t.endswith("}"):
            ids = [self.llvm(x) for x in split_top(t[1:-1])]
            key = "anon:" + t
            if key not in self.names:
                name = "anon%d" % (len([k for k in self.names
                                        if k.startswith("anon:")]) + 1)
                self.decls.append("%%%s = OpTypeStruct %s" % (name, " ".join(ids)))
                self.names[key] = "%%%s" % name
            return self.names[key]
        return None


def split_top(s):
    out, depth, cur = [], 0, ""
    for ch in s:
        if ch in "<{([":
            depth += 1
        elif ch in ">})]":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


# ------------------------------------------------------------------ model
class Param:
    def __init__(self, kind, loc, typ, name, unused):
        self.kind, self.loc, self.typ = kind, loc, typ
        self.name, self.unused = name, unused


class Entry:
    def __init__(self, stage, fn):
        self.stage, self.fn = stage, fn
        self.outputs, self.inputs = [], []


def parse_meta(text):
    nodes = {}
    for line in text.splitlines():
        m = re.match(r"^!(\d+) = !\{(.*)\}$", line.strip())
        if m:
            nodes[m.group(1)] = m.group(2)
    return nodes


def parse_param(body):
    kind = None
    for k in ("air.position", "air.vertex_input", "air.vertex_output",
              "air.fragment_input", "air.buffer", "air.texture", "air.sampler",
              "air.render_target"):
        if '"%s"' % k in body:
            kind = k
            break
    m = re.search(r'"air\.location_index",\s*i32\s+(\d+)', body)
    loc = int(m.group(1)) if m else None
    m = re.search(r'"air\.arg_type_name",\s*!"([^"]+)"', body)
    typ = m.group(1) if m else None
    m = re.search(r'"air\.arg_name",\s*!"([^"]+)"', body)
    name = m.group(1) if m else None
    return Param(kind, loc, typ, name, "air.arg_unused" in body)


def parse_entries(text):
    nodes = parse_meta(text)
    entries = []
    for stage, tag in (("vertex", "!air.vertex"), ("fragment", "!air.fragment")):
        m = re.search(re.escape(tag) + r"\s*=\s*!\{([^}]*)\}", text)
        if not m:
            continue
        for eid in re.findall(r"!(\d+)", m.group(1)):
            body = nodes.get(eid)
            if not body:
                continue
            fn = re.search(r"@([A-Za-z0-9_]+)", body)
            if not fn:
                continue
            ent = Entry(stage, fn.group(1))
            ids = re.findall(r"!(\d+)", body)
            if len(ids) >= 2:
                for pid in re.findall(r"!(\d+)", nodes.get(ids[0], "")):
                    ent.outputs.append(parse_param(nodes.get(pid, "")))
                for pid in re.findall(r"!(\d+)", nodes.get(ids[1], "")):
                    ent.inputs.append(parse_param(nodes.get(pid, "")))
            entries.append(ent)
    return entries


class Block:
    def __init__(self, label):
        self.label = label
        self.phis = []       # raw phi lines
        self.insts = []      # raw instruction lines
        self.term = None     # br/ret/unreachable line


def parse_fn(text, fn_name):
    """Extract ret type, params, blocks of @fn_name from AIR .ll text."""
    m = re.search(r"^define (.+?) @" + re.escape(fn_name) + r"\(", text, re.M)
    if not m:
        return None
    ret_ty = m.group(1).strip()
    start = m.end() - 1
    depth, i = 0, start
    while i < len(text):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                break
        i += 1
    params_txt = text[start + 1:i]
    brace = text.find("{", i)
    if brace < 0:
        return None
    mb = re.search(r"^\}", text[brace:], re.M)
    body = text[brace + 1:brace + mb.start()] if mb else ""
    params = []
    for p in split_top(params_txt):
        toks = p.split()
        params.append(" ".join(toks[:-1]) if len(toks) > 1 else toks[0])
    blocks, cur = [], None
    for line in body.splitlines():
        ln = line.strip()
        if not ln or ln.startswith(";"):
            continue
        mm = re.match(r"^([A-Za-z0-9_.]+):(\s*;.*)?$", ln)
        if mm and not ln.startswith("%"):
            cur = Block(mm.group(1))
            blocks.append(cur)
            continue
        if cur is None:
            cur = Block("entry")
            blocks.append(cur)
        if ln.startswith("br ") or ln.startswith("ret ") or ln == "unreachable":
            cur.term = ln
            continue
        if re.match(r"^%[A-Za-z0-9_.]+ = phi ", ln):
            cur.phis.append(ln)
            continue
        cur.insts.append(ln)
    return ret_ty, params, blocks

class Consts:
    def __init__(self):
        self.f32 = {}
        self.u32 = {}
        self.lines = []

    def f(self, value):
        v = float(value)
        if v not in self.f32:
            name = "c32_%d" % len(self.f32)
            txt = ("%.1f" % v) if (v == int(v) and abs(v) < 1e6) else repr(v)
            self.lines.append("%%%s = OpConstant %%f32 %s" % (name, txt))
            self.f32[v] = "%%%s" % name
        return self.f32[v]

    def u(self, value):
        if value not in self.u32:
            name = "cu_%d" % value
            self.lines.append("%%%s = OpConstant %%u32 %d" % (name, value))
            self.u32[value] = "%%%s" % name
        return self.u32[value]


class FnState:
    def __init__(self, fn=""):
        self.fn = fn
        self.vals = {}
        self.lines = []
        self.label_ids = {}
        self.loads = set()
        self.vconsts = set()



CMP_OPS = {
    "icmp eq": "OpIEqual", "icmp ne": "OpINotEqual",
    "icmp slt": "OpSLessThan", "icmp sgt": "OpSGreaterThan",
    "icmp sle": "OpSLessThanEqual", "icmp sge": "OpSGreaterThanEqual",
    "icmp ult": "OpULessThan", "icmp ugt": "OpUGreaterThan",
    "icmp ule": "OpULessThanEqual", "icmp uge": "OpUGreaterThanEqual",
    "fcmp oeq": "OpFOrdEqual", "fcmp one": "OpFOrdNotEqual",
    "fcmp olt": "OpFOrdLessThan", "fcmp ogt": "OpFOrdGreaterThan",
    "fcmp ole": "OpFOrdLessThanEqual", "fcmp oge": "OpFOrdGreaterThanEqual",
    "fcmp ult": "OpFUnordLessThan", "fcmp ugt": "OpFUnordGreaterThan",
}


def parse_f32_lit(tok):
    tok = tok.strip()
    if tok in ("poison", "undef"):
        return 0.0
    if tok.startswith("0x"):
        import struct
        return struct.unpack("<d", struct.pack("<Q", int(tok, 16)))[0]
    return float(tok)


def strip_meta(s):
    i = s.find(", !")
    return s[:i] if i >= 0 else s


def split_op(rest):
    rest = rest.strip()
    if rest.startswith("tail call"):
        return "call", rest[len("tail call"):].strip()
    if rest.startswith("call"):
        return "call", rest[len("call"):].strip()
    toks = rest.split(None, 1)
    if not toks:
        return "", ""
    return toks[0].rstrip(","), (toks[1] if len(toks) > 1 else "")


def strip_flags(tail):
    out = tail
    for f in ("fast", "nsw", "nuw", "exact", "inbounds", "unanchored", "reassoc",
              "contract", "afn"):
        out = re.sub(r"^" + f + r"\s+", "", out)
    return out


def split_typed(s):
    s = s.strip()
    if not s:
        return "", ""
    if s[0] in "<{[":
        close = {"<": ">", "{": "}", "[": "]"}[s[0]]
        depth = 0
        for i, ch in enumerate(s):
            if ch == s[0]:
                depth += 1
            elif ch == close:
                depth -= 1
                if depth == 0:
                    return s[:i + 1], s[i + 1:].strip()
        return s, ""
    if s.startswith("ptr"):
        m = re.match(r"(ptr(?: addrspace\(\d+\))?)\s+(.*)$", s)
        if m:
            return m.group(1), m.group(2)
        return "ptr", ""
    parts = s.split(None, 1)
    return parts[0], (parts[1] if len(parts) > 1 else "")



def compute_doms(labels, preds, first):
    dom = {l: set(labels) for l in labels}
    if first in dom:
        dom[first] = {first}
    changed = True
    while changed:
        changed = False
        for l in labels:
            if l == first:
                continue
            ps = preds.get(l) or [first]
            inter = set(dom.get(ps[0], set(labels)))
            for p in ps[1:]:
                inter &= dom.get(p, set(labels))
            new = {l} | inter
            if new != dom[l]:
                dom[l] = new
                changed = True
    return dom


def find_loops(labels, succs, dom):
    loops = {}
    for u in labels:
        for v in succs.get(u, []):
            if v in dom.get(u, set()) and v not in loops:
                body = {x for x in labels if v in dom.get(x, set())}
                merge = next((s for s in succs.get(v, []) if s not in body), None)
                if merge:
                    loops[v] = (merge, u)
    return loops


def chain_set(start, succs, loops, limit=64):
    seen = set()
    cur = start
    while cur and cur not in seen and len(seen) < limit:
        if cur in loops:
            break
        seen.add(cur)
        out = succs.get(cur, [])
        if len(out) != 1:
            break
        cur = out[0]
    return seen


def find_selection_merge(t, f, succs, loops):
    if t == f:
        return f
    rt = chain_set(t, succs, loops)
    rf = chain_set(f, succs, loops)
    if f in rt:
        return f
    if t in rf:
        return t
    common = rt & rf
    if not common:
        return None
    cur = t
    while cur in succs:
        if cur in common and cur != t:
            return cur
        out = succs.get(cur, [])
        if len(out) != 1:
            break
        cur = out[0]
    return sorted(common)[0]


def vec_len(ty):
    m = re.match(r"<(\d+) x float>", ty.strip())
    return int(m.group(1)) if m else 4


def branch_targets(term):
    if not term:
        return []
    return re.findall(r"label %([A-Za-z0-9_.]+)", term)


class Translator:
    def __init__(self):
        self.types = TypeTable()
        self.consts = Consts()
        self.entry_meta = []
        self.func_bodies = []

    def val_ref(self, st, tok):
        tok = tok.strip()
        if tok.startswith("%"):
            v = st.vals.get(tok)
            if v is None:
                return "%undef"
            if v[2] in ("value", "forward"):
                return v[0]
            if v[2] == "input":
                tyid = self.types.llvm(v[1])
                loadid = "%%ld_%s_%s" % (st.fn, v[0].lstrip("%"))
                if loadid not in st.loads:
                    st.lines.append("%s = OpLoad %s %s" % (loadid, tyid, v[0]))
                    st.loads.add(loadid)
                return loadid
            return v[0]
        if tok in ("zeroinitializer", "undef"):
            return self.consts.f(0)
        m = re.match(r"^<(.+)>$", tok)
        if m:
            comps = split_top(m.group(1))
            ids = [self.consts.f(parse_f32_lit(c.split()[-1])) for c in comps]
            n = len(ids)
            vid = "%%vc_%s_%d" % (st.fn, len(st.vconsts))
            st.vconsts.add(vid)
            st.lines.append("%s = OpCompositeConstruct %s %s" % (
                vid, self.types.vec(n), " ".join(ids)))
            return vid
        if re.match(r"^(0x[0-9a-fA-F]+|-?[\d.]+(e[+-]?\d+)?)$", tok):
            return self.consts.f(parse_f32_lit(tok))
        return "%undef"

    def build_entry(self, ent, ret_ty, params, blocks, issues):
        st = FnState(ent.fn)
        fn, stage, types = ent.fn, ent.stage, self.types
        ubo = None
        for i, p in enumerate(ent.inputs):
            if p.kind == "air.buffer":
                ubo = i
            elif p.kind in ("air.vertex_input", "air.fragment_input") and not p.unused:
                vty = "<%d x float>" % int(p.typ[5:]) if (p.typ and p.typ.startswith("float") and len(p.typ) > 5) else "float"
                var = ("%%in_%s" if p.kind == "air.vertex_input" else "%%fin_%s") % p.name
                st.vals["%%%d" % i] = (var, vty, "input")
            elif p.kind == "air.position" and stage == "fragment" and not p.unused:
                st.vals["%%%d" % i] = ("%var_fragcoord", "<4 x float>", "input")
        if ubo is not None:
            st.vals["%%%d" % ubo] = ("%var_mvp", "%%ubo", "ubo")

        for l in [b.label for b in blocks]:
            st.label_ids[l] = "%%L_%s_%s" % (fn, l.replace(".", "_"))
        for b in blocks:
            for ln in b.insts:
                mm2 = re.match(r"^(%\S+) = ", ln)
                if mm2:
                    nm = mm2.group(1)
                    st.vals.setdefault(nm, ("%%v_%s_%s" % (fn, nm.lstrip("%")), None, "forward"))
        refs = set()

        labels = [b.label for b in blocks]
        preds = {l: [] for l in labels}
        succs = {}
        for b in blocks:
            succs[b.label] = branch_targets(b.term)
            for tgt in succs[b.label]:
                if tgt in preds:
                    preds[tgt].append(b.label)
        refs = set()
        for b in blocks:
            for p in b.phis:
                refs.update(re.findall(r",\s*%([A-Za-z0-9_.]+)\s*\]", p))
            refs.update(branch_targets(b.term))
        missing = [r for r in refs if r not in st.label_ids]
        if missing and "entry" in st.label_ids:
            for r in missing:
                st.label_ids[r] = st.label_ids["entry"]
        dom = compute_doms(labels, preds, labels[0]) if labels else {}
        loops = find_loops(labels, succs, dom)
        sel = {}
        # SPIR-V: a loop merge block may only be reached from inside the loop.
        # LLVM do-while shapes jump straight to the merge from the preheader,
        # so clone the merge for those external predecessors.
        for header, (merge, latch) in list(loops.items()):
            body = {x for x in labels if header in dom.get(x, set())}
            ext = [p for p in preds.get(merge, []) if p not in body]
            if not ext:
                continue
            srcb = next((b for b in blocks if b.label == merge), None)
            if srcb is None:
                continue
            clone = Block(merge + "_ext")
            local = set()
            for ln in srcb.insts:
                mm3 = re.match(r"^(%\S+) = ", ln)
                if mm3:
                    local.add(mm3.group(1))

            def rn(text):
                for nm in local:
                    text = re.sub(r"(?<![\w.])" + re.escape(nm) + r"(?![\w])",
                                  nm + "_e", text)
                return text

            for pline in srcb.phis:
                mm3 = re.match(r"^(%\S+) = phi (.*)$", pline)
                if not mm3:
                    continue
                nm, rest = mm3.groups()
                ty, rest = split_typed(rest)
                kept = []
                for pp in re.findall(r"\[[^\]]*\]", rest):
                    mm4 = re.search(r",\s*%([A-Za-z0-9_.]+)\s*\]", pp)
                    blk = mm4.group(1) if mm4 else ""
                    if blk in ext or (blk not in labels and "entry" in ext):
                        kept.append(pp)
                if kept:
                    clone.phis.append("%%%s_e = phi %s %s" % (nm.lstrip("%"), ty,
                                                            " ".join(kept)))
                    local.add(nm)
            for ln in srcb.insts:
                clone.insts.append(rn(ln))
            clone.term = rn(srcb.term) if srcb.term else None
            newphis = []
            for pline in srcb.phis:
                mm3 = re.match(r"^(%\S+) = phi (.*)$", pline)
                if not mm3:
                    newphis.append(pline)
                    continue
                nm, rest = mm3.groups()
                ty, rest = split_typed(rest)
                kept = []
                for pp in re.findall(r"\[[^\]]*\]", rest):
                    mm4 = re.search(r",\s*%([A-Za-z0-9_.]+)\s*\]", pp)
                    blk = mm4.group(1) if mm4 else ""
                    if blk not in ext and not (blk not in labels and "entry" in ext):
                        kept.append(pp)
                if kept:
                    newphis.append("%%%s = phi %s %s" % (nm.lstrip("%"), ty,
                                                        " ".join(kept)))
            srcb.phis = newphis
            for p in ext:
                pb = next((b for b in blocks if b.label == p), None)
                if pb and pb.term:
                    pb.term = re.sub(r"(label %)" + re.escape(merge) + r"(?=[,\s]|$)",
                                     r"\g<1>" + merge + "_ext", pb.term)
            blocks.append(clone)
            labels.append(clone.label)
            st.label_ids[clone.label] = "%%L_%s_%s" % (fn, clone.label.replace(".", "_"))
        back_edges = set()
        for h2, (m2, la2) in loops.items():
            back_edges.add((la2, h2))
        bylabel = {b.label: b for b in blocks}
        ordered, seen2 = [], set()

        def walk(l):
            if l in seen2 or l not in bylabel:
                return
            seen2.add(l)
            ordered.append(bylabel[l])
            for t in branch_targets(bylabel[l].term):
                if (l, t) not in back_edges:
                    walk(t)

        if labels:
            walk(labels[0])
        for b in blocks:
            if b not in ordered:
                ordered.append(b)
        blocks[:] = ordered

        succs2 = {b.label: branch_targets(b.term) for b in blocks}
        ret_merge = None
        for b in blocks:
            if b.term and b.term.startswith("br i1") and b.label not in loops:
                mm = re.match(r"br i1 (%\S+), label %([A-Za-z0-9_.]+), label %([A-Za-z0-9_.]+)", b.term)
                if not mm:
                    continue
                tgt = find_selection_merge(mm.group(2), mm.group(3), succs2, loops)
                if tgt:
                    sel[b.label] = tgt
                else:
                    # both arms terminate: reroute every return through one
                    # shared merge block so the selection is structured
                    if ret_merge is None:
                        ret_merge = Block("__ret")
                        ret_merge.term = "ret void"
                        for bb in blocks:
                            if bb.term and bb.term.startswith("ret "):
                                bb.ret_saved = bb.term
                                bb.term = "br label %__ret"
                        blocks.append(ret_merge)
                        st.label_ids["__ret"] = "%%L_%s___ret" % fn
                    sel[b.label] = "__ret"

        ret_seen = False
        for b in blocks:
            st.lines.append("%s = OpLabel" % st.label_ids[b.label])
            for pline in b.phis:
                mm = re.match(r"^(%\S+) = phi (.*)$", pline)
                if not mm:
                    continue
                name, rest = mm.groups()
                ty, rest2 = split_typed(rest)
                pairs = re.findall(r"\[\s*([^,\]]+),\s*%([A-Za-z0-9_.]+)\s*\]", rest2)
                ops = []
                for v, bk in pairs:
                    vt = v.strip()
                    if ty.strip() in ("i32", "i64", "i16", "i8") and re.match(r"^-?\d+$", vt):
                        vid = self.consts.u(int(vt) & 0xffffffff)
                    else:
                        vid = self.val_ref(st, vt)
                    ops.append("%s %s" % (vid, st.label_ids.get(bk, "%undef")))
                rid = "%%v_%s_%s" % (fn, name.lstrip("%"))
                st.lines.append("%s = OpPhi %s %s" % (rid, types.llvm(ty), " ".join(ops)))
                st.vals[name] = (rid, ty, "value")
            for iline in b.insts:
                self.emit_inst(st, fn, stage, iline, issues)
            if b.label in loops:
                st.lines.append("OpLoopMerge %s %s None" % (
                    st.label_ids.get(loops[b.label][0], "%undef"),
                    st.label_ids.get(loops[b.label][1], "%undef")))
            elif b.label in sel:
                st.lines.append("OpSelectionMerge %s None" %
                                st.label_ids.get(sel[b.label], "%undef"))
            if b.term is None:
                st.lines.append("OpReturn")
                ret_seen = True
            elif b.term.startswith("br label"):
                saved = getattr(b, "ret_saved", None)
                if saved:
                    self.emit_ret(st, fn, stage, ret_ty, ent, saved, terminate=False)
                st.lines.append("OpBranch %s" % st.label_ids.get(b.term.split("%")[-1].strip(), "%undef"))
            elif b.term.startswith("br i1"):
                m = re.match(r"br i1 (%\S+), label %([A-Za-z0-9_.]+), label %([A-Za-z0-9_.]+)", b.term)
                if not m:
                    issues.append("unparsed br: " + b.term)
                    st.lines.append("OpUnreachable")
                    continue
                st.lines.append("OpBranchConditional %s %s %s" % (
                    self.val_ref(st, m.group(1)),
                    st.label_ids.get(m.group(2), "%undef"),
                    st.label_ids.get(m.group(3), "%undef")))
            elif b.term.startswith("ret "):
                self.emit_ret(st, fn, stage, ret_ty, ent, b.term)
                ret_seen = True
        if not ret_seen:
            st.lines.append("OpReturn")
        self.last_st = st
        self.last_dbg = (succs, loops, sel)
        self.func_bodies.append((fn, st.lines))
        self.entry_meta.append(ent)

    def emit_inst(self, st, fn, stage, line, issues):
        """Structured dispatch: split off operands at top-level commas."""
        m = re.match(r"^(%\S+) = (.*)$", line)
        if not m:
            return
        dst, rest = m.group(1), strip_meta(m.group(2))
        op, tail = split_op(rest)
        fnmap = {
            "getelementptr": self.op_gep, "load": self.op_load,
            "store": self.op_store, "shufflevector": self.op_shuffle,
            "extractvalue": self.op_extractvalue, "insertvalue": self.op_insertvalue,
            "extractelement": self.op_extractelement,
            "insertelement": self.op_insertelement, "select": self.op_select,
            "call": self.op_call, "fadd": None, "fsub": None, "fmul": None,
            "fdiv": None, "frem": None, "add": None, "sub": None, "mul": None,
            "icmp": None, "fcmp": None,
        }
        if op in ("fadd", "fsub", "fmul", "fdiv", "frem",
                  "add", "sub", "mul"):
            spir = {"fadd": "OpFAdd", "fsub": "OpFSub", "fmul": "OpFMul",
                    "fdiv": "OpFDiv", "frem": "OpFRem", "add": "OpIAdd",
                    "sub": "OpISub", "mul": "OpIMul"}[op]
            self._bin(st, dst, tail, issues, line, spir)
            return
        if op in ("icmp", "fcmp"):
            pred, rest2 = (tail.split(None, 1) + [""])[:2]
            spir = CMP_OPS.get(op + " " + pred)
            if not spir:
                issues.append("unsupported: " + line)
                return
            self._bin(st, dst, rest2, issues, line, spir, bool_out=True)
            return
        if op in ("zext", "sext", "trunc", "bitcast", "ptrtoint",
                  "inttoptr", "fpext", "fptrunc"):
            mm = re.match(r"(.+?) (\S+) to (\S+)$", tail)
            if not mm:
                issues.append("unsupported: " + line)
                return
            sty, src, dty = mm.groups()
            sid = self.val_ref(st, src)
            if self.types.llvm(sty) == self.types.llvm(dty):
                st.vals[dst] = (sid, dty, "value")
            else:
                rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
                st.lines.append("%s = OpBitcast %s %s" %
                                (rid, self.types.llvm(dty), sid))
                st.vals[dst] = (rid, dty, "value")
            return
        h = fnmap.get(op)
        if h is None:
            issues.append("unsupported: " + line)
            return
        h(st, dst, tail, issues, line)

    def _bin(self, st, dst, tail, issues, line, spir, bool_out=False):
        parts = split_top(strip_flags(tail))
        if len(parts) < 2:
            issues.append("unsupported: " + line)
            return
        ty, a = split_typed(parts[0])
        b_raw = parts[1].strip()
        b = b_raw if b_raw.startswith("<") else (b_raw.split()[-1] if b_raw else "%undef")
        is_int = (bool_out or spir in ("OpIAdd", "OpISub", "OpIMul")) and                  ty.strip().startswith("i")

        def ref(tok):
            t = tok.strip()
            if is_int and re.match(r"^-?\d+$", t):
                return self.consts.u(int(t) & 0xffffffff)
            return self.val_ref(st, t)

        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        out = "%bool" if bool_out else self.types.llvm(ty)
        st.lines.append("%s = %s %s %s %s" % (rid, spir, out, ref(a), ref(b)))
        st.vals[dst] = (rid, "i1" if bool_out else ty, "value")

    def op_gep(self, st, dst, tail, issues, line):
        if "ptr addrspace(2)" not in tail:
            issues.append("unsupported: " + line)
            return
        idx = re.findall(r"i(?:32|64) (-?\d+)", tail)
        if not idx:
            issues.append("unsupported: " + line)
            return
        col = int(idx[-1])
        ac = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        pm = "%%pmat_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpAccessChain %%ptr_u_mat4 %%var_mvp %%const0u" % pm)
        st.lines.append("%s = OpAccessChain %%ptr_u_v4 %s %%const%du" % (ac, pm, col))
        st.vals[dst] = (ac, "ptr", "ptr")

    def op_load(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        ty = parts[0].strip()
        ptr = parts[1].split()[-1] if len(parts) > 1 else "%undef"
        lid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpLoad %s %s" %
                        (lid, self.types.llvm(ty), self.val_ref(st, ptr)))
        st.vals[dst] = (lid, ty, "value")

    def op_store(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        ty, val = split_typed(parts[0])
        ptr = parts[1].split()[-1] if len(parts) > 1 else "%undef"
        st.lines.append("OpStore %s %s" % (self.val_ref(st, ptr),
                                           self.val_ref(st, val)))

    def op_shuffle(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        if len(parts) < 3:
            issues.append("unsupported: " + line)
            return
        a_ty, a = split_typed(parts[0])
        b_ty, b = split_typed(parts[1])
        mty, mask = split_typed(parts[2])
        n = vec_len(mty)
        na = vec_len(a_ty)
        nb = vec_len(b_ty)
        if mask.strip() == "zeroinitializer":
            comps = [0] * n
        else:
            comps = [int(x) for x in re.findall(r"i32 (-?\d+)", mask)]
            comps += [0] * (n - len(comps))
        a_id = self.val_ref(st, a)
        b_id = self.val_ref(st, b)
        if a in ("undef", "poison"):
            a_id = "%%undef_v_%s_a" % (st.fn + "_" + dst.lstrip("%"))
            st.lines.append("%s = OpUndef %s" % (a_id, self.types.llvm(a_ty)))
        if b in ("undef", "poison"):
            b_id = "%%undef_v_%s_b" % (st.fn + "_" + dst.lstrip("%"))
            st.lines.append("%s = OpUndef %s" % (b_id, self.types.llvm(b_ty)))
        out = []
        for c in comps:
            if c < 0 or c >= na + nb or (a == "undef" and c < na) or (b == "undef" and c >= na):
                out.append("0xffffffff")
            else:
                out.append(str(c))
        ty = "<%d x float>" % n
        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpVectorShuffle %s %s %s %s" % (
            rid, self.types.llvm(ty), a_id, b_id, " ".join(out)))
        st.vals[dst] = (rid, ty, "value")

    def op_extractvalue(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        ty, src = split_typed(parts[0])
        idx = parts[1].strip()
        prev = st.vals.get(src)
        if prev and prev[2] == "texval":
            if idx == "0":
                st.vals[dst] = (prev[0], "<4 x float>", "value")
            return
        inner = ty.strip()
        if inner.startswith("<{") and inner.endswith("}>"):
            inner = inner[1:-1]
        members = split_top(inner[1:-1]) if inner.startswith("{") else []
        out_ty = members[int(idx)] if (members and int(idx) < len(members)) else ty
        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpCompositeExtract %s %s %s" %
                        (rid, self.types.llvm(out_ty), self.val_ref(st, src), idx))
        st.vals[dst] = (rid, out_ty, "value")

    def op_insertvalue(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        sty, src = split_typed(parts[0])
        _, val = split_typed(parts[1])
        idx = parts[2].strip()
        sid = self.types.llvm(sty)
        base = self.val_ref(st, src)
        if src == "undef":
            base = "%%ubase_%s_%s" % (st.fn, dst.lstrip("%"))
            st.lines.append("%s = OpUndef %s" % (base, sid))
        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpCompositeInsert %s %s %s %s" %
                        (rid, sid, self.val_ref(st, val), base, idx))
        st.vals[dst] = (rid, sty, "value")

    def op_extractelement(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        ty, src = split_typed(parts[0])
        idx = parts[1].split()[-1]
        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpCompositeExtract %%f32 %s %s" %
                        (rid, self.val_ref(st, src), idx))
        st.vals[dst] = (rid, "float", "value")

    def op_insertelement(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        ty, src = split_typed(parts[0])
        _, val = split_typed(parts[1])
        idx = parts[2].split()[-1]
        if src in ("undef", "poison"):
            base = "%%ubase_%s_%s" % (st.fn, dst.lstrip("%"))
            st.lines.append("%s = OpUndef %s" % (base, self.types.llvm(ty)))
        else:
            base = self.val_ref(st, src)
        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpCompositeInsert %s %s %s %s" %
                        (rid, self.types.llvm(ty), self.val_ref(st, val),
                         base, idx))
        st.vals[dst] = (rid, ty, "value")

    def op_select(self, st, dst, tail, issues, line):
        parts = split_top(tail)
        _, cond = split_typed(parts[0])
        ty, a = split_typed(parts[1])
        _, b = split_typed(parts[2])
        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpSelect %s %s %s %s" % (
            rid, self.types.llvm(ty), self.val_ref(st, cond),
            self.val_ref(st, a), self.val_ref(st, b)))
        st.vals[dst] = (rid, ty, "value")

    def op_call(self, st, dst, tail, issues, line):
        m = re.match(r"(?:fast |nnan |ninf )*(\S+) @air\.convert\.([a-z])\.\S+\.([a-z])\.\S+\((.*?)\)", tail)
        if m:
            dty, kind, sty, args = m.groups()
            a = split_top(args)
            src = a[0].split()[-1] if a else "%undef"
            rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
            if kind == "u":
                st.lines.append("%s = OpConvertFToU %%u32 %s" % (rid, self.val_ref(st, src)))
                st.vals[dst] = (rid, "i32", "value")
            else:
                st.lines.append("%s = OpConvertUToF %%f32 %s" % (rid, self.val_ref(st, src)))
                st.vals[dst] = (rid, "float", "value")
            return
        if "air.sample_texture_2d" not in tail:
            issues.append("unsupported: " + line)
            return
        mm = re.search(r"@air\.sample_texture_2d\S*\((.*)\)", tail)
        if not mm:
            issues.append("unsupported: " + line)
            return
        args = split_top(mm.group(1))
        coord = args[2].split()[-1] if len(args) > 2 else "%undef"
        tl = "%%tex_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpLoad %%sampled %%var_tex" % tl)
        rid = "%%v_%s_%s" % (st.fn, dst.lstrip("%"))
        st.lines.append("%s = OpImageSampleImplicitLod %%v4 %s %s" %
                        (rid, tl, self.val_ref(st, coord)))
        st.vals[dst] = (rid, "<4 x float>", "texval")

    def emit_ret(self, st, fn, stage, ret_ty, ent, term, terminate=True):
        tail = term[len("ret "):].strip()
        ty, val = split_typed(tail)
        if ty == "void" or not val:
            if terminate:
                st.lines.append("OpReturn")
            return
        src = self.val_ref(st, val)
        if stage == "fragment":
            st.lines.append("OpStore %%fout_%s %s" % (fn, src))
            if terminate:
                st.lines.append("OpReturn")
            return
        for i, p in enumerate(ent.outputs):
            rid = "%%retv_%s_%d" % (fn, i)
            if p.kind == "air.vertex_output" and p.typ == "float2":
                st.lines.append("%s = OpCompositeExtract %%v2 %s %d" % (rid, src, i))
                st.lines.append("OpStore %%vout_%s %s" % (p.name, rid))
            else:
                st.lines.append("%s = OpCompositeExtract %%v4 %s %d" % (rid, src, i))
                if p.kind == "air.position":
                    st.lines.append("OpStore %%gl_pos_%s %s" % (fn, rid))
                elif p.kind == "air.vertex_output":
                    st.lines.append("OpStore %%vout_%s %s" % (p.name, rid))
        st.lines.append("OpReturn")


def emit_module(entries_by_fn, tr, issues):
    A = []
    types = tr.types
    # interface lists
    iface = {}
    for ent in tr.entry_meta:
        names = []
        for p in ent.inputs:
            if p.kind in ("air.vertex_input", "air.fragment_input") and not p.unused:
                names.append("%%in_%s" % p.name if p.kind == "air.vertex_input"
                             else "%%fin_%s" % p.name)
        for p in ent.outputs:
            if p.kind == "air.position":
                names.append("%%gl_pos_%s" % ent.fn)
            elif p.kind == "air.vertex_output":
                names.append("%%vout_%s" % p.name)
        if ent.stage == "fragment":
            names.append("%%fout_%s" % ent.fn)
        iface[ent.fn] = names

    A.append("; generated by air_to_spvasm.py (general)")
    A.append("OpCapability Shader")
    A.append("OpMemoryModel Logical GLSL450")
    for ent in tr.entry_meta:
        model = "Vertex" if ent.stage == "vertex" else "Fragment"
        A.append("OpEntryPoint %s %%%s \"%s\" %s" %
                 (model, ent.fn, ent.fn, " ".join(iface[ent.fn])))
    for ent in tr.entry_meta:
        if ent.stage == "fragment":
            A.append("OpExecutionMode %%%s OriginUpperLeft" % ent.fn)

    dec = set()
    for ent in tr.entry_meta:
        for p in ent.inputs:
            if p.kind in ("air.vertex_input", "air.fragment_input") and not p.unused:
                n = "in_%s" % p.name if p.kind == "air.vertex_input" else "fin_%s" % p.name
                if n in dec:
                    continue
                dec.add(n)
                A.append("OpDecorate %%%s Location %d" % (n, p.loc))
        for p in ent.outputs:
            if p.kind == "air.position":
                A.append("OpDecorate %%gl_pos_%s BuiltIn Position" % ent.fn)
            elif p.kind == "air.vertex_output":
                A.append("OpDecorate %%vout_%s Location %d" % (p.name, p.loc))
        if ent.stage == "fragment":
            A.append("OpDecorate %%fout_%s Location 0" % ent.fn)
    A.append("OpMemberDecorate %ubo 0 Offset 0")
    A.append("OpMemberDecorate %ubo 0 ColMajor")
    A.append("OpMemberDecorate %ubo 0 MatrixStride 16")
    A.append("OpDecorate %ubo Block")
    A.append("OpDecorate %var_mvp DescriptorSet 0")
    A.append("OpDecorate %var_mvp Binding 0")
    A.append("OpDecorate %var_tex DescriptorSet 0")
    A.append("OpDecorate %var_tex Binding 1")

    # types (order matters for spirv-as)
    A.append("%void = OpTypeVoid")
    A.append("%f32 = OpTypeFloat 32")
    A.append("%bool = OpTypeBool")
    A.append("%i32 = OpTypeInt 32 1")
    A.append("%u32 = OpTypeInt 32 0")
    A.append("%const0u = OpConstant %u32 0")
    A.append("%const1u = OpConstant %u32 1")
    A.append("%const2u = OpConstant %u32 2")
    A.append("%const3u = OpConstant %u32 3")
    A.append("%v2 = OpTypeVector %f32 2")
    A.append("%v3 = OpTypeVector %f32 3")
    A.append("%v4 = OpTypeVector %f32 4")
    A.append("%mat4 = OpTypeMatrix %v4 4")
    A.append("%ubo = OpTypeStruct %mat4")
    A.append("%ptr_u_ubo = OpTypePointer Uniform %ubo")
    A.append("%ptr_u_mat4 = OpTypePointer Uniform %mat4")
    A.append("%ptr_u_v4 = OpTypePointer Uniform %v4")
    A.append("%image = OpTypeImage %f32 2D 0 0 0 1 Unknown")
    A.append("%sampled = OpTypeSampledImage %image")
    A.append("%ptr_uc_sampled = OpTypePointer UniformConstant %sampled")
    A.append("%ptr_input_v2 = OpTypePointer Input %v2")
    A.append("%ptr_input_v3 = OpTypePointer Input %v3")
    A.append("%ptr_input_v4 = OpTypePointer Input %v4")
    A.append("%ptr_output_v2 = OpTypePointer Output %v2")
    A.append("%ptr_output_v4 = OpTypePointer Output %v4")
    A.append("%ftype = OpTypeFunction %void")
    A.extend(types.decls)
    A.extend(tr.consts.lines)

    declared = set()
    for ent in tr.entry_meta:
        for p in ent.inputs:
            if p.kind in ("air.vertex_input", "air.fragment_input") and not p.unused:
                n = "in_%s" % p.name if p.kind == "air.vertex_input" else "fin_%s" % p.name
                if n in declared:
                    continue
                declared.add(n)
                if p.typ and p.typ.startswith("float") and len(p.typ) > 5:
                    ptr = "%%ptr_input_v%s" % p.typ[5:]
                else:
                    ptr = "%ptr_input_v4"
                A.append("%%%s = OpVariable %s Input" % (n, ptr))
        for p in ent.outputs:
            if p.kind == "air.position":
                A.append("%%gl_pos_%s = OpVariable %%ptr_output_v4 Output" % ent.fn)
            elif p.kind == "air.vertex_output":
                ptr = "%ptr_output_v2" if p.typ == "float2" else "%ptr_output_v4"
                A.append("%%vout_%s = OpVariable %s Output" % (p.name, ptr))
        if ent.stage == "fragment":
            A.append("%%fout_%s = OpVariable %%ptr_output_v4 Output" % ent.fn)
    A.append("%var_mvp = OpVariable %ptr_u_ubo Uniform")
    A.append("%var_tex = OpVariable %ptr_uc_sampled UniformConstant")

    for fn, body in tr.func_bodies:
        A.append("%%%s = OpFunction %%void None %%ftype" % fn)
        A.extend(body)
        A.append("OpFunctionEnd")
    return "\n".join(x for x in A if x) + "\n"


def main():
    out = sys.argv[1]
    files = sys.argv[2:]
    tr = Translator()
    issues = []
    seen = set()
    for path in files:
        text = open(path).read()
        for ent in parse_entries(text):
            if ent.fn in seen:
                continue
            seen.add(ent.fn)
            r = parse_fn(text, ent.fn)
            if r is None:
                issues.append("cannot parse body of " + ent.fn)
                continue
            ret_ty, params, blocks = r
            tr.build_entry(ent, ret_ty, params, blocks, issues)
    # assign fragment_input locations in order (AIR has no explicit loc)
    for ent in tr.entry_meta:
        n = 0
        for p in ent.inputs:
            if p.kind == "air.fragment_input" and p.loc is None:
                p.loc = n
                n += 1
        m = 0
        for p in ent.outputs:
            if p.kind == "air.vertex_output":
                p.loc = m
                m += 1
    if not tr.entry_meta:
        raise SystemExit("no entries found")
    for ent in tr.entry_meta:
        print("entry %s stage=%s" % (ent.fn, ent.stage))
    for i in issues:
        print("ISSUE:", i)
    if issues:
        raise SystemExit("unsupported instructions: %d" % len(issues))
    open(out, "w").write(emit_module(None, tr, issues))
    print("wrote", out)


if __name__ == "__main__":
    main()
