# -*- coding: utf-8 -*-
import os, collections, time, sys, traceback
D = r"D:\codes\ai-input\data\dict"
def load():
    rows=[]
    for name in ("common-mit.tsv","hsk-basic.tsv"):
        with open(os.path.join(D,name),encoding="utf-8") as f:
            for line in f:
                c=line.rstrip("\n").split("\t")
                if len(c)<2: continue
                w,py=c[0],c[1]
                if not w or not py: continue
                s=py.split()
                if not s or any(not x for x in s): continue
                rows.append(tuple(s))
    return rows
M={}
for ch in "abc": M[ch]="2"
for ch in "def": M[ch]="3"
for ch in "ghi": M[ch]="4"
for ch in "jkl": M[ch]="5"
for ch in "mno": M[ch]="6"
for ch in "pqrs": M[ch]="7"
for ch in "tuv": M[ch]="8"
for ch in "wxyz": M[ch]="9"
def DIG(s):
    out=[]
    for c in s: out.append(M.get(c,"?"))
    return "".join(out)
seqs=load(); uniq=set(seqs)
children=[{}]; term=[[]]
for seq in uniq:
    cur=0
    for syl in seq:
        nxt=children[cur].get(syl)
        if nxt is None:
            nxt=len(children); children[cur][syl]=nxt; children.append({}); term.append([])
        cur=nxt
    term[cur].append(seq)
SD={}
def sd(s):
    v=SD.get(s)
    if v is None: v=DIG(s); SD[s]=v
    return v
def match(digits,limit=200000):
    t=time.perf_counter()
    seen=set(); stack=[(0,0)]; visited=0; hits=[]
    while stack:
        node,pos=stack.pop()
        k=(node,pos)
        if k in seen: continue
        seen.add(k); visited+=1
        if visited>limit: return visited,len(hits),(time.perf_counter()-t)*1000,["超限"]
        ch=children[node]
        if pos==len(digits):
            for s in term[node]: hits.append(s)
            continue
        d=digits[pos]; rest=digits[pos:]
        for syl,c in ch.items():
            f=sd(syl)
            if f[0]==d: stack.append((c,pos+1))
            if len(f)>1 and digits.startswith(f,pos): stack.append((c,pos+len(f)))
            if len(f)>len(rest) and f.startswith(rest):
                for s in term[c]: hits.append(s+("".join(["|半:",syl]),))
    return visited,len(hits),(time.perf_counter()-t)*1000,[ " ".join(x) for x in hits[:5]]
for q in ("96","54","954","9923","95464","9426"):
    try:
        v,h,ms,ex=match(q)
        print(f"{q}: 状态{v} 命中{h} py{ms:.1f}ms {ex}")
    except Exception as e:
        print(q,"ERR",repr(e)); traceback.print_exc()
