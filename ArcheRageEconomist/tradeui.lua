AE_TradeUI={}
local U=AE_TradeUI
local journal,reserves
function U.skin(w)
 local ok=pcall(function()
  local bg=w:CreateDrawable('ui/common/default.dds','editbox_df','background')
  bg:AddAnchor('TOPLEFT',w,-5,-5);bg:AddAnchor('BOTTOMRIGHT',w,5,5)
 end)
 if not ok then pcall(function()
  local bg=w:CreateColorDrawable(.92,.86,.72,.98,'background')
  bg:AddAnchor('TOPLEFT',w,-5,-5);bg:AddAnchor('BOTTOMRIGHT',w,5,5)
 end) end
end
local function panel(id,height)
 ADDON:ImportObject(4);ADDON:ImportObject(13);ADDON:ImportObject(8)
 local w=UIParent:CreateWidget('window',id,'UIParent')
 U.skin(w)
 w:SetExtent(530,height);w:AddAnchor('CENTER','UIParent',0,0);w:SetUILayer('system')
 return w
end
local function button(w,id,label,x,y,width,fn)
 local b=w:CreateChildWidget('button',id,0,true)
 b:SetExtent(width,28);b:AddAnchor('TOPLEFT',w,x,y);b:SetStyle('text_default');b:SetText(label)
 if fn then b:SetHandler('OnClick',fn) end
 b:Show(true);return b
end
local function caption(w,id,text,x,y,width)
 local label
 local ok=pcall(function()
  label=w:CreateChildWidget('label',id,0,true)
  if label.SetExtent then label:SetExtent(width,22)
  else label:SetWidth(width);label:SetHeight(22) end
  label:AddAnchor('TOPLEFT',w,x,y)
  pcall(function() label.style:SetAlign(ALIGN_LEFT or 1) end)
  pcall(function() label.style:SetColor(.16,.11,.07,1) end)
  label:SetText(text);label:Show(true)
 end)
 if ok then return label end
 if label then pcall(function() label:Show(false) end) end
 -- Older clients may lack a label widget. Prefer a plain, non-interactive text area.
 local flat
 local ready=pcall(function()
  flat=w:CreateChildWidget('editboxmultiline',id..'Plain',0,true)
  flat:SetExtent(width,26);flat:AddAnchor('TOPLEFT',w,x,y)
  flat:EnablePick(false);flat.style:SetColorByKey('default')
  flat:SetText(text);flat:Show(true)
 end)
 if ready then return flat end
 if flat then pcall(function() flat:Show(false) end) end
 return button(w,id..'Text',text,x,y,width)
end
U.caption=caption
