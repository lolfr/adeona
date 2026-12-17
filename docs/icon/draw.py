import cairocffi as cairo, math, sys
S=1024
def rrect(c,x,y,w,h,r):
    # continuous-ish corners
    c.new_sub_path()
    c.arc(x+w-r,y+r,r,-math.pi/2,0); c.arc(x+w-r,y+h-r,r,0,math.pi/2)
    c.arc(x+r,y+h-r,r,math.pi/2,math.pi); c.arc(x+r,y+r,r,math.pi,3*math.pi/2); c.close_path()
def shield(c,cx,top,w,h):
    l=cx-w/2; r=cx+w/2; bot=top+h
    c.move_to(cx,top)
    c.curve_to(cx+w*0.22,top+h*0.08, r-w*0.05,top+h*0.10, r,top+h*0.12)
    c.line_to(r,top+h*0.46)
    c.curve_to(r,top+h*0.74, cx+w*0.28,bot-h*0.08, cx,bot)
    c.curve_to(cx-w*0.28,bot-h*0.08, l,top+h*0.74, l,top+h*0.46)
    c.line_to(l,top+h*0.12)
    c.curve_to(l+w*0.05,top+h*0.10, cx-w*0.22,top+h*0.08, cx,top)
    c.close_path()
surf=cairo.ImageSurface(cairo.FORMAT_ARGB32,S,S); c=cairo.Context(surf)
# ombre portée de la plaque
for i in range(18,0,-1):
    rrect(c,100,100+i*0.9,824,824,186); c.set_source_rgba(0,0,0,0.012); c.fill()
# plaque
g=cairo.LinearGradient(0,100,0,924); g.add_color_stop_rgb(0,0.30,0.62,1.0); g.add_color_stop_rgb(1,0.02,0.30,0.84)
rrect(c,100,100,824,824,186); c.set_source(g); c.fill()
# reflet haut
g2=cairo.LinearGradient(0,100,0,520); g2.add_color_stop_rgba(0,1,1,1,0.22); g2.add_color_stop_rgba(1,1,1,1,0)
rrect(c,100,100,824,824,186); c.set_source(g2); c.fill()
# bouclier : ombre puis blanc
cx=512; top=230; w=500; h=580
for i in range(14,0,-1):
    c.save(); c.translate(0,10+i*0.6); shield(c,cx,top,w+i*1.2,h+i*1.2); c.set_source_rgba(0,0.05,0.25,0.018); c.fill(); c.restore()
shield(c,cx,top,w,h)
gs=cairo.LinearGradient(0,top,0,top+h); gs.add_color_stop_rgb(0,1,1,1); gs.add_color_stop_rgb(1,0.90,0.94,1.0)
c.set_source(gs); c.fill()
# barres
bw=58; gap=30; n=4; total=n*bw+(n-1)*gap; x0=cx-total/2; base=top+h*0.70
hs=[95,160,225,290]
for i,hh in enumerate(hs):
    x=x0+i*(bw+gap)
    rrect(c,x,base-hh,bw,hh,16)
    if i<3:
        gb=cairo.LinearGradient(0,base-hh,0,base); gb.add_color_stop_rgb(0,0.12,0.52,1.0); gb.add_color_stop_rgb(1,0.02,0.34,0.86)
        c.set_source(gb)
    else:
        c.set_source_rgba(0.04,0.36,0.88,0.22)
    c.fill()
surf.write_to_png('icon_1024.png')
