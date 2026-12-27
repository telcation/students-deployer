import sys,zipfile,re
out,war,cls,*jars=sys.argv[1:]
seen=set(); svc={}
o=zipfile.ZipFile(out,'w',zipfile.ZIP_DEFLATED)
def add(n,b):
    if n in seen: return
    seen.add(n); o.writestr(n,b)
add('META-INF/MANIFEST.MF','Manifest-Version: 1.0\r\nMain-Class: launcher.Main\r\nMulti-Release: true\r\n\r\n')
import os
for f in os.listdir(cls+'/launcher'): add('launcher/'+f,open(cls+'/launcher/'+f,'rb').read())
add('app.war',open(war,'rb').read())
for j in jars:
    z=zipfile.ZipFile(j)
    for n in z.namelist():
        if n.endswith('/') or n.endswith('module-info.class') or re.match(r'META-INF/([^/]*\.(SF|RSA|DSA)|MANIFEST\.MF|INDEX\.LIST|maven/)',n): continue
        if n.startswith('META-INF/services/'): svc.setdefault(n,[]).append(z.read(n).decode().strip()); continue
        add(n,z.read(n))
for n,l in svc.items(): add(n,'\n'.join(l)+'\n')
o.close()
