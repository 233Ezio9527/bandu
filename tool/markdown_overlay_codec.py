"""Independent bounded reader for legacy and compact presentation evidence."""
import base64
import json
import zlib


def read_overlay(config,base):
    assert isinstance(config,str) and len(config)<=262144
    if not config.startswith('md2:'):
        return json.loads(config)
    compressed=base64.b64decode(config[4:],validate=True)
    decoder=zlib.decompressobj()
    raw=decoder.decompress(compressed,262145)
    assert len(raw)<=262144 and decoder.eof and not decoder.unused_data and not decoder.unconsumed_tail
    assert not decoder.flush()
    value=json.loads(raw.decode('utf-8'))
    palette=value['s'];assert len(palette)<=256
    assert all(isinstance(s,str) for s in palette)
    for key in ('r','h','i'):assert len(value[key])<=4096
    def span(entry):
        a,n=entry[:2];assert type(a) is type(n) is int and a>=0 and n>0 and a+n<=65536
        return base+a,base+a+n
    runs=[]
    for entry in value['r']:
        a,b=span(entry);index=entry[2];assert type(index) is int and 0<=index<len(palette)
        runs.append([a,b,palette[index],None,None])
    return {'runs':runs,'syntax':[list(span(e)) for e in value['h']],
            'images':[[*span(e),e[2],e[3]] for e in value['i']]}
