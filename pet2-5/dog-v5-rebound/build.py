"""Atlas bindings and dependent clips. Run with arch -x86_64 /usr/local/bin/python3 build.py."""
from pathlib import Path
import io, json, math, zipfile
from xml.etree import ElementTree as ET
from PIL import Image, ImageChops, ImageDraw, ImageFilter

OUT = Path(__file__).resolve().parent
SRC = OUT / 'assets/components'
SIZE = (900, 900)


def png(im):
    data = io.BytesIO()
    im.save(data, 'PNG')
    return data.getvalue()


def bind(mode):
    typing = mode == 'type'
    dy = -90 if typing else 0
    layers = []
    images = {}
    merged = Image.new('RGBA', SIZE)

    def add(name, asset, pivot, world, scale, cw=0, keep=None, feather=0):
        im = Image.open(SRC / (asset + '.png')).convert('RGBA')
        spec = dict(name=name, asset=asset, pivotPx=pivot, worldPivot=world,
                    scale=scale, clockwiseDeg=cw, z=len(layers)*10)
        if asset not in ('keyboard','mouse'):
            alpha = im.getchannel('A').filter(ImageFilter.MinFilter(7)).filter(ImageFilter.GaussianBlur(1.4))
            im.putalpha(ImageChops.darker(im.getchannel('A'),alpha))
        if keep:
            mask = Image.new('L', im.size)
            ImageDraw.Draw(mask).polygon(keep, fill=255)
            mask = mask.filter(ImageFilter.GaussianBlur(feather))
            path = 'masks/' + mode + '_' + name + '.png'
            mask.save(OUT/path)
            spec.update(mask=path, keepPolygon=keep, featherPx=feather)
            im.putalpha(ImageChops.multiply(im.getchannel('A'), mask))
        a = math.radians(cw)
        c, s = math.cos(a)/scale, math.sin(a)/scale
        x, y = world
        inv = (c, s, pivot[0]-c*x-s*y, -s, c, pivot[1]+s*x-c*y)
        layer = im.convert('RGBa').transform(SIZE, Image.Transform.AFFINE, inv,
                    Image.Resampling.BICUBIC).convert('RGBA')
        merged.alpha_composite(layer)
        images[name] = layer
        spec['layer'] = f'layers/{mode}/{name}.png'
        layer.save(OUT/spec['layer'])
        layers.append(spec)

    add('tail','tail',(40,300),(612,654+dy),.61,5)
    add('far','hindleg_L',(95,569),(351,793+dy),.54,0,
        [(0,419),(290,419),(290,570),(0,570)],10)
    add('far_fold','hindleg_L',(110,304),(370,694+dy),.87,-15,
        [(0,117) if typing else (62,188),(70,218),(190,257),(290,253),
         (290,378),(177,406),(135,402),(99,383),(0,368),
         (0,300) if typing else (29,290)],3)
    add('near_toes','hindleg_R',(193,590),(554,805+dy),.54,0,
        [(0,358),(292,358),(292,590),(0,590)],12)
    add('body','body',(390,460),(506,590+dy),.64,17,
        [(0,0),(751,0),(751,449),(572,658),(482,737),(0,737)],7)
    add('haunch','hindleg_R',(146,146),(605,689+dy),.68,186,
        [(0,0),(292,0),(292,313),(163,313),(63,265),(0,180)],16)
    if typing:
        add('keyboard','keyboard',(0,0),(220,674),.51)
        add('mouse','mouse',(0,0),(96,673),.56)
    add('foreleg_L','foreleg_L',(110,160),(306,480) if typing else (339,566),
        .60 if typing else .57, 34 if typing else 6,
        [(0,129),(115,155),(196,193),(210,291),(230,375),(230,611),(0,611)],19)
    add('foreleg_R','foreleg_R',(116,160),(494,445) if typing else (494,560),
        .58,2,[(0,198),(98,162),(232,99),(232,610),(0,610)],16)
    add('head','head',(311,540),(406,497+dy*.6),.68)
    merged.save(OUT/f'{mode}.png')
    with zipfile.ZipFile(OUT/f'{mode}.ora','w') as z:
        z.writestr('mimetype','image/openraster')
        root = ET.Element('image',w='900',h='900',version='0.0.3')
        stack = ET.SubElement(root,'stack')
        for name, image in reversed(images.items()):
            src = 'data/'+name+'.png'
            ET.SubElement(stack,'layer', name=name, src=src, x='0', y='0')
            z.writestr(src,png(image))
        z.writestr('stack.xml',ET.tostring(root))
        z.writestr('mergedimage.png',png(merged))
        z.writestr('Thumbnails/thumbnail.png',png(merged.resize((256,256))))
    for n in (320,191):
        small = merged.resize((n,n), Image.Resampling.LANCZOS)
        for bg in ('black','checker'):
            out = Image.new('RGB',(n,n),'black')
            if bg=='checker':
                draw = ImageDraw.Draw(out)
                for i in range(20):
                    for j in range(20):
                        draw.rectangle((i*n//20,j*n//20,(i+1)*n//20,(j+1)*n//20),
                                       ('#777a80','#d8d9dc')[(i+j)%2])
            out.paste(small,mask=small.getchannel('A'))
            out.save(OUT/f'evidence/{mode}_{n}_{bg}.png')
    return layers


if __name__ == '__main__':
    for sub in ('masks','layers/type','layers/idle','evidence'):
        (OUT/sub).mkdir(parents=True,exist_ok=True)
    from motion import animate
    rig = dict(schema='pet25d-dog-atlas-rig-v5-rebound', canvas=dict(width=900,height=900,
               groundY=820,origin='top-left'), components='assets/components',
               poses={mode:bind(mode) for mode in ('idle','type')})
    animate(OUT,rig)
    (OUT/'dog_atlas_rig.json').write_text(json.dumps(rig,indent=2)+'\n')
    overview = Image.new('RGB',(1022,640))
    for i,mode in enumerate(('idle','type')):
        for n,x in ((320,0),(191,640)):
            for j,bg in enumerate(('black','checker')):
                preview = Image.open(OUT/f'evidence/{mode}_{n}_{bg}.png')
                overview.paste(preview,(x+j*n,320*i))
    overview.save(OUT/'evidence/overview.png')
