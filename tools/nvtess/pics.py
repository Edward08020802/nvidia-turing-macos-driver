#!/usr/bin/env python3
# pics.py <a.raw> <b.raw> [out.png]: tessdraw's six pictures from two runs: how many pixels differ, and both rows as one PNG
import sys,zlib,struct
a,b=(open(f,'rb').read() for f in sys.argv[1:3]); n=128*128*4; bad=0
for k in range(6):
    x,y=a[k*n:k*n+n],b[k*n:k*n+n]; cov=sum(x[i:i+3]!=x[:3] for i in range(0,n,4)); d=[max(abs(x[i+j]-y[i+j]) for j in range(3)) for i in range(0,n,4)]
    far=sum(v>8 for v in d); bad+=cov<500 or far>cov*0.03
    print('picture %d: surface covers %d pixels, %d differ by more than 8/255'%(k,cov,far))
if len(sys.argv)>3:
    rows=b''.join(b'\0'+b''.join(r[k*n+y*512:k*n+y*512+512] for k in range(6)) for r in (a,b) for y in range(128)); ch=lambda t,d: struct.pack('>I',len(d))+t+d+struct.pack('>I',zlib.crc32(t+d))
    open(sys.argv[3],'wb').write(b'\x89PNG\r\n\x1a\n'+ch(b'IHDR',struct.pack('>IIBBBBB',768,256,8,6,0,0,0))+ch(b'IDAT',zlib.compress(rows))+ch(b'IEND',b''))
sys.exit(bool(bad))
