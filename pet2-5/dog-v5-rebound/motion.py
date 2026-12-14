"""v5 dependent exposures, from the original keyed art and v5 rest bindings."""
import hashlib
import json
import math
from functools import lru_cache

import cv2
import numpy as np
from PIL import Image, ImageChops, ImageDraw, ImageFilter


def ease(t, start=0, end=1):
    u = min(1, max(0, (t-start)/(end-start)))
    return u*u*(3-2*u)


def mix(a,b,t):
    if isinstance(a,(list,tuple)):
        return [mix(x,y,t) for x,y in zip(a,b,strict=True)]
    return a+(b-a)*t


def pose_between(a,b,t):
    spec = dict(b)
    for field in ('worldPivot','scale','clockwiseDeg','keepPolygon'):
        if field in a:
            spec[field] = mix(a[field],b[field],t)
    return spec


def sitting(idle,t):
    # Last turn drawing: left forepaw is in swing, right supports the chest.
    # Each tuple is world pivot, uniform scale, clockwise angle, start/end time.
    start = {
        'tail': ((534,477),.56,-17,.03,.94),
        'far': ((465,768),.54,0,.13,.59),
        'far_fold': ((415,609),.74,-15,.12,.81),
        'near_toes': ((670,778),.54,-8,.38,.86),
        'body': ((514,549),.56,12,.10,.84),
        'haunch': ((625,596),.53,177,.15,.86),
        'foreleg_L': ((349,551),.57,-2,0,.35),
        'foreleg_R': ((494,560),.58,2,0,1),
        'head': ((401,520),.62,0,.08,1),
    }
    for target in idle:
        name = target['name']
        world,scale,cw,lo,hi = start[name]
        src = dict(target,worldPivot=world,scale=scale,clockwiseDeg=cw)
        if name in ('far','near_toes'):
            src['keepPolygon'] = [(x,245 if i<2 else y)
                                  for i,(x,y) in enumerate(target['keepPolygon'])]
        u = ease(t,lo,hi)
        p = pose_between(src,target,u)
        if name=='body':
            # Keep the standing hip socket behind the folding thigh until seated.
            tucked = [(0,0),(751,0),(751,405),(492,580),(394,669),(0,737)]
            p['keepPolygon'] = mix(tucked,target['keepPolygon'],ease(t,.65,.94))
        if name=='haunch':
            # The standing silhouette needs the full outer edge above the hock.
            p['keepPolygon'][-1] = [0,mix(265,180,ease(t,.64,.97))]
        arc = math.sin(math.pi*u)
        p['worldPivot'][1] -= arc*{'far':32,'near_toes':35,'foreleg_L':15}.get(name,0)
        if name=='head':
            p['worldPivot'][1] += 15*math.sin(math.pi*ease(t,.16,.98))
            p['clockwiseDeg'] -= arc*1.5
        yield p


def reaching(poses,t):
    idle = {p['name']:p for p in poses['idle']}
    for target in poses['type']:
        name = target['name']
        if name in ('keyboard','mouse'):
            # The desk enters from below the canvas and settles before contact.
            x,y = target['worldPivot']
            yield dict(target,worldPivot=(x,mix(901,y,ease(t,0,.74))))
            continue
        u = ease(t,.02,.94)
        if name=='foreleg_L':
            u = ease(t,0,1)
        elif name=='foreleg_R':
            u = ease(t,.06,.96)
        p = pose_between(idle[name],target,u)
        if name=='far_fold':
            p['keepPolygon'] = mix(idle[name]['keepPolygon'],target['keepPolygon'],ease(t,.05,.7))
        if name.startswith('foreleg'):
            p['worldPivot'][1] -= math.sin(math.pi*u)*(45 if name=='foreleg_L' else 39)
        yield p


@lru_cache(maxsize=10)
def source(path):
    im = Image.open(path).convert('RGBA')
    if path.stem not in ('keyboard','mouse'):
        a = im.getchannel('A')
        edge = a.filter(ImageFilter.MinFilter(7)).filter(ImageFilter.GaussianBlur(1.4))
        im.putalpha(ImageChops.darker(a,edge))
    return im


def render(root,parts):
    out = Image.new('RGBA',(900,900))
    for part in parts:
        im = source(root/'assets/components'/(part['asset']+'.png'))
        if 'keepPolygon' in part:
            mask = Image.new('L',im.size)
            ImageDraw.Draw(mask).polygon([tuple(pt) for pt in part['keepPolygon']],fill=255)
            mask = mask.filter(ImageFilter.GaussianBlur(part['featherPx']))
            im = im.copy()
            im.putalpha(ImageChops.multiply(im.getchannel('A'),mask))
        theta = math.radians(part['clockwiseDeg'])
        c,s = math.cos(theta)/part['scale'],math.sin(theta)/part['scale']
        x,y = part['worldPivot']
        px,py = part['pivotPx']
        inv = (c,s,px-c*x-s*y,-s,c,py+s*x-c*y)
        layer = im.convert('RGBa').transform(out.size,Image.Transform.AFFINE,inv,
                                             Image.Resampling.BICUBIC).convert('RGBA')
        out.alpha_composite(layer)
    return out


def registered(root,matrices,key,i):
    # Same premultiplied cubic sampling as the walk/turn packager.
    im = np.asarray(Image.open(root/f'assets/{key}/frame_{i:02d}.png').convert('RGBA'),np.float32)/255
    mat = np.float32(matrices[key][i])
    alpha = im[...,3]
    rgb = cv2.warpAffine(im[...,:3]*alpha[...,None],mat,(900,900),flags=cv2.INTER_CUBIC)
    a = cv2.warpAffine(alpha,mat,(900,900),flags=cv2.INTER_CUBIC).clip(0,1)
    a[821:] = 0
    rgb = np.divide(rgb,np.maximum(a[...,None],1e-6),out=np.zeros_like(rgb),where=a[...,None]>1e-6)
    return Image.fromarray((np.dstack((rgb.clip(0,1),a))*255).round().astype(np.uint8))


def evidence(root,name,frames):
    n = 191
    cols = 8 if len(frames)==32 else 6
    for bg in ('black','checker'):
        out = Image.new('RGB',(n,n))
        if bg=='checker':
            draw = ImageDraw.Draw(out)
            for i in range(0,n,10):
                for j in range(0,n,10):
                    draw.rectangle((i,j,i+9,j+9),('#777a80','#d8d9dc')[(i//10+j//10)%2])
        seq = []
        sheet = Image.new('RGB',(cols*n,len(frames)//cols*n))
        for i,frame in enumerate(frames):
            im = out.copy()
            small = frame.resize(out.size,Image.Resampling.LANCZOS)
            im.paste(small,mask=small.getchannel('A'))
            sheet.paste(im,(i%cols*n,i//cols*n))
            seq.append(im)
        path = root/f'evidence/{name}_191_{bg}'
        sheet.save(path.with_suffix('.png'))
        loop = seq+seq[-2:0:-1]
        duration = [10*(round((i+1)*100/24)-round(i*100/24)) for i in range(len(loop))]
        loop[0].save(path.with_suffix('.gif'),save_all=True,append_images=loop[1:],
                     loop=0,duration=duration,optimize=False)


def animate(root,rig):
    rig.update(json.loads((root/'source_registration.json').read_text()))
    rig['sourcePolicy'] = ('User atlas keyed components from v1, unmodified walk and turn sprites '
                           'and registration from v4; originalIdentity for comparison only.')
    rig['revision'] = 'atlas-rig-v5-rebound'
    rig['rest'] = dict(origin=[0,0],scale=1,rotationDeg=0,translation=[0,0],
                       pretransformed=True,pivotField='worldPivot',drawOrder='ascending z')
    rig['planes'] = dict(idleForefeetY=820,typeSeatOffsetY=-90,keyboardOrigin=[220,674],
                         mouseOrigin=[96,673],clipPropsToGround=False)
    actions = rig['actions'] = {}
    for mode,label in [('idle','Idle_BreatheTail'),('type','Type')]:
        typing = mode=='type'
        angles = {'tail':2.5 if typing else 3.5,'head':.4 if typing else .6}
        if typing:
            angles.update(foreleg_L=.85,foreleg_R=1.1)
        motion = {}
        for part in rig['poses'][mode]:
            name = part['name']
            amp = angles.get(name,0)
            motion[name] = dict(pivot=part['worldPivot'],amplitudeDeg=amp,
                                limitsDeg=[-amp,amp],restDeg=0,
                                periodSec=1 if name.startswith('foreleg') else 2,
                                phaseRad=math.pi if name=='foreleg_R' else 0)
        actions['AN_Dog2D_'+label] = dict(fps=24,frames=[1,48],loop=True,neutral=mode+'.png',
            motion=dict(rootBobPx=0,formula='amplitudeDeg * sin(2*pi*t/periodSec + phaseRad)',
                        layers=motion))
    matrices = rig['poseScaleNormalization']['perFrameRegistrationMatrices']
    for key,ms in matrices.items():
        actions['AN_Dog2D_'+key.title()] = dict(fps=24,frames=[1,24],loop=key=='walk',
            exposureFrames=24//len(ms),sourceSpriteCount=len(ms),
            sprites=[f'assets/{key}/frame_{i:02d}.png' for i in range(len(ms))])
    poses = rig['poses']
    idle,typing = [Image.open(root/(mode+'.png')).convert('RGBA') for mode in ('idle','type')]
    entry = [('walk',0),('turn',0),('turn',1),('turn',2)]
    walk = [registered(root,matrices,key,i) for key,i in entry for _ in range(3)]
    walk += [render(root,sitting(poses['idle'],i/19)) for i in range(19)]+[idle]
    reach = [idle]+[render(root,reaching(poses,i/11)) for i in range(1,11)]+[typing]
    for name,label,frames in [('walk_to_sit','WalkToSit',walk),('idle_to_type','IdleToType',reach)]:
        directory = root/'assets/transitions'/name
        directory.mkdir(exist_ok=True,parents=True)
        paths = []
        for i,frame in enumerate(frames):
            path = directory/f'frame_{i:02d}.png'
            frame.save(path)
            paths.append(str(path.relative_to(root)))
        actions['AN_Dog2D_'+label] = dict(fps=24,frames=[1,len(frames)],loop=False,
            reversible=True,sequence=paths,wholeFrameSequence=f'assets/transitions/{name}/frame_XX.png')
        evidence(root,name,frames)
    rig['walkEntry'] = dict(registeredSprites=entry,exposureFrames=3,componentStartIndex=12)
    for clip,first,last in [('WalkToSit','Walk','Idle_BreatheTail'),('IdleToType','Idle_BreatheTail','Type')]:
        actions['AN_Dog2D_'+clip].update(sourceState='AN_Dog2D_'+first,targetState='AN_Dog2D_'+last)
    files = [p for folder in ('assets','layers','masks') for p in (root/folder).rglob('*.png')]
    files += [root/f for f in ('idle.png','type.png','source_registration.json','build.py','motion.py')]
    rig['sha256'] = {str(p.relative_to(root)):hashlib.sha256(p.read_bytes()).hexdigest()
                     for p in sorted(files)}
