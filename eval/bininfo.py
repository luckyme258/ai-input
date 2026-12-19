import struct
b=open(r"D:\codes\ai-input\zig\dict.bin","rb").read()
off=4+2+2
names=["entry_count","full_count","initial_count","syl_count","hot_count","hot_idx_count","pool_len","syl_pool_len","off_entries","off_full","off_initials","off_syllables","off_hot","off_hot_idx","off_pool","off_syl_pool","total_len","t9_node_count","t9_edge_count","t9_leaf_count","off_t9_cbase","off_t9_lbase","off_t9_esyl","off_t9_echild","off_t9_leaf"]
v=struct.unpack_from("<%dI"%len(names),b,off)
d=dict(zip(names,v))
for k in ("total_len","t9_node_count","t9_edge_count","t9_leaf_count","off_t9_cbase","off_t9_lbase","off_t9_esyl","off_t9_echild","off_t9_leaf"):
    print(k,d[k])
print("file",len(b))
print("tree bytes", len(b)-d["off_t9_cbase"]-0)
