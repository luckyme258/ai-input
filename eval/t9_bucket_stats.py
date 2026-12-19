import collections
rows=[]
for f in ('data/dict/common-mit.tsv','data/dict/hsk-basic.tsv'):
    for line in open(f,encoding='utf-8'):
        p=line.rstrip('\n').split('\t')
        if len(p)<2: continue
        w,py=p[0],p[1]
        syls=[s for s in py.split("'") if s]
        if not syls: continue
        rows.append((w,syls))
print("词条",len(rows))
dig=lambda c:'22233344455566677778889999'[ord(c)-ord('a')] if 'a'<=c<='z' else '?'
byinit=collections.Counter()
bysyl=collections.Counter()
for w,syls in rows:
    byinit[dig(syls[0][0])]+=1
    bysyl[syls[0]]+=1
print("按首字母数字分桶(词数):",dict(sorted(byinit.items())))
print("最大桶", max(byinit.values()), "平均", round(sum(byinit.values())/len(byinit),1))
print("不同首音节数",len(bysyl),"最大首音节桶",bysyl.most_common(5))
# 平均音节数字长度
tot=0
for w,syls in rows: tot+=sum(len(s) for s in syls)
print("平均全拼数字长度", round(tot/len(rows),2))
