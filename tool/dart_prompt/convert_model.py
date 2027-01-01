"""Converts the int8 file of DART-Prompt-308M from MatMulInteger to MatMulNBits.

The int8 weights, scales and zero points do not change. ONNX Runtime then
quantizes activations in its MatMulNBits kernel, in blocks, and the decisions
of the model agree between ARM, x86 and WebAssembly.

Usage, with onnx/model_quantized.onnx of Harvard-LocalLegends/DART-Prompt-308M
at revision 9567424164877da2913039fbaa9d3d2565ea0abe:

  uv run --with onnx --with numpy python tool/dart_prompt/convert_model.py \\
    <model_quantized.onnx> <dart_prompt_308m_int8_weights.onnx>
"""
import collections
import sys

import numpy as np
import onnx
from onnx import helper as h
from onnx import numpy_helper as nh


def build(source,path,level=4,block=128):
    m=onnx.load(source);g=m.graph
    I={i.name:i for i in g.initializer};C={n.output[0]:n.attribute[0].t for n in g.node if n.op_type=='Constant' and n.attribute[0].name=='value'}
    val=lambda x:nh.to_array(I[x] if x in I else C[x])
    P={o:n for n in g.node for o in n.output};U=collections.defaultdict(list)
    for n in g.node:
        for x in n.input:U[x].append(n)
    new={};drop=set();used=0;sh=collections.Counter()
    for n in list(g.node):
        if n.op_type!='MatMulInteger':continue
        d=P[n.input[0]];assert d.op_type=='DynamicQuantizeLinear'
        cast,=U[n.output[0]];assert cast.op_type=='Cast'
        mul,=U[cast.output[0]];assert mul.op_type=='Mul'
        sm=P[[x for x in mul.input if x!=cast.output[0]][0]];assert sm.op_type=='Mul'
        ws=[x for x in sm.input if x!=d.output[1]][0]
        W=val(n.input[1]);zp=val(n.input[3]) if len(n.input)>3 and n.input[3] else np.zeros(1,W.dtype);S=val(ws).astype(np.float32).reshape(-1)
        assert W.ndim==2;K,N=W.shape;sh[(W.dtype.name,S.size,int(np.abs(zp.astype(int)).max()))]+=1
        off=128 if W.dtype==np.int8 else 0
        u=(W.astype(np.int16)+off);z=np.broadcast_to(zp.astype(np.int16).reshape(-1)+off,(N,));u=u.astype(np.uint8)
        nb=-(-K//block);B=np.empty((N,nb*block),np.uint8);B[:]=z[:,None].astype(np.uint8);B[:,:K]=u.T
        base=f'nb{used}';ins=[d.input[0],base+'_B',base+'_s']
        g.initializer.append(nh.from_array(B.reshape(N,nb,block),base+'_B'))
        g.initializer.append(nh.from_array(np.repeat(np.broadcast_to(S,(N,))[:,None],nb,1).astype(np.float32).reshape(-1),base+'_s'))
        if (z!=128).any():
            g.initializer.append(nh.from_array(np.repeat(z[:,None],nb,1).astype(np.uint8).reshape(-1),base+'_z'));ins.append(base+'_z')
        new[mul.output[0]]=h.make_node('MatMulNBits',ins,[mul.output[0]],name=base,domain='com.microsoft',K=K,N=N,bits=8,block_size=block,accuracy_level=level)
        drop|={id(n),id(cast),id(mul)};used+=1
    nodes=[new[n.output[0]] if n.output[0] in new else n for n in g.node if id(n) not in drop or n.output[0] in new]
    outs={o.name for o in g.output}
    while True:
        live={x for n in nodes for x in n.input}|outs|{x for n in nodes for a in n.attribute if a.type==5 for q in a.g.node for x in q.input}
        k=[n for n in nodes if any(o in live for o in n.output)]
        if len(k)==len(nodes):break
        nodes=k
    del g.node[:];g.node.extend(nodes)
    keep=[i for i in g.initializer if i.name in live];del g.initializer[:];g.initializer.extend(keep)
    if not any(o.domain=='com.microsoft' for o in m.opset_import):m.opset_import.append(h.make_opsetid('com.microsoft',1))
    onnx.save(m,path);print(path,'replaced',used,'left',sum(n.op_type=='MatMulInteger' for n in nodes),dict(sh))

build(sys.argv[1], sys.argv[2])
