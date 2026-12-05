--[[
========================================================================
 gHOST Key — Validador ao vivo (cola isso ANTES do resto do Xghost
 Universal, no topo do mesmo arquivo/execução).
------------------------------------------------------------------------
 O que faz:
  - Lê getgenv().Key (definida pelo jogador antes de executar).
  - Confere na hora, direto na API do Firebase (Firestore REST), se essa
    key existe, não expirou e não foi banida.
  - Trava anti-compartilhamento: a PRIMEIRA pessoa que usar uma key fica
    "dona" dela (grava o HWID + UserId). Se outra pessoa/aparelho tentar
    usar a MESMA key depois, é bloqueado na hora.
  - Se der qualquer problema, mostra um aviso bonito na tela do jogo,
    copia o link do site e do Discord pro clipboard, e para por ali
    (não deixa o resto do script rodar).

 Requisitos: as regras do Firestore do projeto (ghost-ban) precisam
 permitir leitura/escrita na coleção "activeKeys" (são as regras abertas
 que já estão documentadas no index.html do site — ver o arquivo de
 regras separado).
========================================================================
]]

local FIREBASE_PROJECT_ID = "ghost-ban"
local FIRESTORE_BASE = "https://firestore.googleapis.com/v1/projects/"
  .. FIREBASE_PROJECT_ID .. "/databases/(default)/documents/activeKeys/"

local SITE_URL = "https://ghost-keygeneratorcomghostvercelapp-phi.vercel.app/"
local DISCORD_URL = "https://discord.gg/Sf4hYqYkQt"

-- ---------- deteccao universal de HTTP entre executores ----------
local function getHttpRequest()
  if syn and syn.request then return syn.request end
  if http and http.request then return http.request end
  if http_request then return http_request end
  if request then return request end
  if fluxus and fluxus.request then return fluxus.request end
  return nil
end
local httpRequest = getHttpRequest()

-- ---------- deteccao universal de HWID entre executores ----------
local function getHWID()
  local ok, id

  ok, id = pcall(function() return gethwid() end)
  if ok and id and id ~= "" then return tostring(id) end

  ok, id = pcall(function() return get_hwid() end)
  if ok and id and id ~= "" then return tostring(id) end

  ok, id = pcall(function() return syn.get_hwid() end)
  if ok and id and id ~= "" then return tostring(id) end

  ok, id = pcall(function() return gethostname and gethostname() end)
  if ok and id and id ~= "" then return "host_" .. tostring(id) end

  -- Último recurso: gera um ID aleatório e salva num arquivo local, pra
  -- continuar sendo o "mesmo aparelho" nas próximas vezes (só funciona em
  -- executores com writefile/readfile/isfile liberados).
  local okFile = pcall(function() return isfile ~= nil end)
  if okFile then
    local path = "ghostkey_hwid.txt"
    local okRead, existing = pcall(function()
      if isfile(path) then return readfile(path) end
      return nil
    end)
    if okRead and existing and existing ~= "" then
      return "soft_" .. existing
    end
    local newId = "GEN" .. tostring(math.random(100000, 999999)) .. tostring(os.time())
    pcall(function() writefile(path, newId) end)
    return "soft_" .. newId
  end

  return "unknown_hwid"
end

-- ---------- notificacao + aviso ----------
local function notify(titulo, texto, duracao)
  pcall(function()
    game:GetService("StarterGui"):SetCore("SendNotification", {
      Title = titulo,
      Text = texto,
      Duration = duracao or 8
    })
  end)
end

local function copiarLinks()
  pcall(function()
    if setclipboard then
      setclipboard(SITE_URL .. " | Discord: " .. DISCORD_URL)
    end
  end)
end

local function bloquear(motivo)
  notify("gHOST Key — bloqueado", motivo, 10)
  warn("[gHOST Key] Bloqueado: " .. motivo)
  warn("[gHOST Key] Site: " .. SITE_URL)
  warn("[gHOST Key] Discord: " .. DISCORD_URL)
  copiarLinks()
end

-- ---------- helpers Firestore REST ----------
local HttpService = game:GetService("HttpService")

local function fsGet(key)
  if not httpRequest then return nil, "sem suporte a HTTP nesse executor" end
  local ok, res = pcall(function()
    return httpRequest({
      Url = FIRESTORE_BASE .. HttpService:UrlEncode(key),
      Method = "GET"
    })
  end)
  if not ok or not res then return nil, "falha na requisição HTTP" end
  if res.StatusCode == 404 then return false end -- key não existe
  if res.StatusCode ~= 200 then return nil, "erro HTTP " .. tostring(res.StatusCode) end
  local okJson, data = pcall(function() return HttpService:JSONDecode(res.Body) end)
  if not okJson then return nil, "resposta inválida do servidor" end
  return data
end

local function fsPatchHwid(key, hwid, userId)
  if not httpRequest then return false end
  local url = FIRESTORE_BASE .. HttpService:UrlEncode(key)
    .. "?updateMask.fieldPaths=hwid&updateMask.fieldPaths=robloxUserId"
  local body = HttpService:JSONEncode({
    fields = {
      hwid = { stringValue = hwid },
      robloxUserId = { integerValue = tostring(userId) }
    }
  })
  local ok = pcall(function()
    httpRequest({
      Url = url,
      Method = "PATCH",
      Headers = { ["Content-Type"] = "application/json" },
      Body = body
    })
  end)
  return ok
end

local function fieldStr(fields, name)
  if fields and fields[name] and fields[name].stringValue then
    return fields[name].stringValue
  end
  return nil
end
local function fieldBool(fields, name)
  if fields and fields[name] and fields[name].booleanValue ~= nil then
    return fields[name].booleanValue
  end
  return false
end
local function fieldIntOrNil(fields, name)
  if fields and fields[name] then
    if fields[name].integerValue then return tonumber(fields[name].integerValue) end
    if fields[name].doubleValue then return fields[name].doubleValue end
  end
  return nil
end

-- ---------- validacao principal ----------
-- Filosofia: só BLOQUEIA quando confirma um problema de verdade (key banida,
-- expirada ou presa a outro aparelho). Qualquer falha TÉCNICA (executor sem
-- suporte a request/http_request, sem internet, key ainda não registrada no
-- Firebase porque foi gerada antes dessa proteção existir, etc) deixa
-- passar — só avisa. Isso evita travar o jogo inteiro por causa de um
-- problema de conexão, mantendo só a trava de "precisa ter uma key".
local function validarKey()
  local key = getgenv().Key

  if not key or key == "" then
    bloquear("Nenhuma key definida. Pega a sua em " .. SITE_URL)
    return false
  end

  if not httpRequest then
    notify("gHOST Key", "Checagem online indisponível nesse executor, liberando sem trava extra.", 6)
    return true
  end

  local data, err = fsGet(key)
  if data == nil then
    notify("gHOST Key", "Sem conexão com o servidor agora, liberando sem trava extra.", 6)
    return true
  end
  if data == false then
    -- Key não tem registro no Firebase (pode ser uma key antiga de antes
    -- dessa proteção existir) — não bloqueia, só avisa.
    notify("gHOST Key", "Key sem registro online (provavelmente antiga), liberando mesmo assim.", 6)
    return true
  end

  local fields = data.fields or {}
  if fieldBool(fields, "banned") then
    bloquear("Essa key foi banida. Fala no Discord se achar que foi engano: " .. DISCORD_URL)
    return false
  end

  local expiresAtMs = fieldIntOrNil(fields, "expiresAtMs")
  if expiresAtMs and expiresAtMs > 0 then
    local nowMs = os.time() * 1000
    if nowMs >= expiresAtMs then
      bloquear("Sua key expirou. Gera uma nova em " .. SITE_URL)
      return false
    end
  end

  local myHwid = getHWID()
  local myUserId = game:GetService("Players").LocalPlayer.UserId

  local savedHwid = fieldStr(fields, "hwid")
  if not savedHwid or savedHwid == "" then
    -- Primeira vez que essa key é usada: vincula ao aparelho/jogador atual.
    fsPatchHwid(key, myHwid, myUserId)
  elseif savedHwid ~= myHwid then
    bloquear("Essa key já está vinculada a outro aparelho. Cada key é de uma pessoa só. Gera a sua em " .. SITE_URL)
    return false
  end

  return true
end

if not validarKey() then
  return -- não deixa o resto do script rodar
end

notify("gHOST Key", "Key validada! Carregando o Xghost Universal...", 4)

--[[ A partir daqui continua o restante do xvideo.lua normalmente. ]]
local SC=function(t0)pcall(function()game:GetService"StarterGui":SetCore("SendNotification",{Title="Xghost Universal",Text=t0,Duration=5})end)end SC"carregando..."
local ok_ex,ex_nm=pcall(function()return identifyexecutor and identifyexecutor()end)if ok_ex and ex_nm and not tostring(ex_nm):lower():find("delta",1,true)then SC"Execute este script pelo Delta."do return end end
local DC,D1,D2="edwww444/SAitama","https://discord.gg/6A9w4nFmBv","https://discord.gg/2mSffY6ab"
local g,w,HR,HS,UT=game,workspace,"HumanoidRootPart",Enum.HumanoidStateType,Enum.UserInputType
local e=function(n)return g:GetService(n)end
local b,R,U,L,C=e"Players",e"RunService",e"UserInputService",e"Lighting",e"CoreGui"
local p=b.LocalPlayer
local s,I,z,Z,rg={e={},spv=50,jpv=100,fv=60,hv=10},Instance.new,Vector3.new,Vector3.zero,Color3.fromRGB
local H,CF=e"HttpService","xvideo_cfg.json"
local j={t={},v={}}pcall(function()local o=H:JSONDecode(readfile(CF))if type(o)=="table"then j.t=o.t or{}j.v=o.v or{}j.img=o.img j.keyv=o.keyv j.keyexp=o.keyexp j.lang=o.lang j.theme=o.theme end end)
if j.keyexp and os.time()>j.keyexp then SC"Sua key expirou. Pegue uma key nova no Discord."do return end end
for k0,v in pairs(j.v)do s[k0]=v end
local sv0 local sv=function()if sv0 then return end sv0=true task.delay(1,function()sv0=nil pcall(function()writefile(CF,H:JSONEncode(j))end)end)end
local o1,F=pcall(function()return loadstring(g:HttpGet("https://sirius.menu/rayfield"))()end)if not o1 or not F then SC("Rayfield falhou: "..tostring(F):sub(1,80))do return end end
local function mkTheme(sp)local t={}for k0,a,b0,c0 in sp:gmatch"(%w+)=(%d+),(%d+),(%d+);"do t[k0]=rg(tonumber(a),tonumber(b0),tonumber(c0))end return t end local THEMES={roxo=mkTheme("TextColor=240,230,255;Background=36,24,54;Topbar=52,34,78;Shadow=20,12,32;NotificationBackground=40,28,60;NotificationActionsBackground=200,170,255;TabBackground=60,40,90;TabStroke=90,60,130;TabBackgroundSelected=180,140,240;TabTextColor=230,215,255;SelectedTabTextColor=30,15,50;ElementBackground=48,32,72;ElementBackgroundHover=60,42,90;SecondaryElementBackground=40,26,62;ElementStroke=85,58,125;SecondaryElementStroke=70,46,105;SliderBackground=120,80,180;SliderProgress=190,150,250;SliderStroke=210,175,255;ToggleBackground=40,26,62;ToggleEnabled=190,150,250;ToggleDisabled=100,80,130;ToggleEnabledStroke=210,175,255;ToggleDisabledStroke=120,95,155;ToggleEnabledOuterStroke=120,80,180;ToggleDisabledOuterStroke=70,50,100;DropdownSelected=60,42,90;DropdownUnselected=44,30,66;InputBackground=44,30,66;InputStroke=110,80,160;PlaceholderColor=170,150,200;"),azul=mkTheme("TextColor=230,242,255;Background=24,39,54;Topbar=34,56,78;Shadow=12,22,32;NotificationBackground=28,44,60;NotificationActionsBackground=170,212,255;TabBackground=40,65,90;TabStroke=60,95,130;TabBackgroundSelected=140,190,240;TabTextColor=215,235,255;SelectedTabTextColor=15,32,50;ElementBackground=32,52,72;ElementBackgroundHover=42,66,90;SecondaryElementBackground=26,44,62;ElementStroke=58,92,125;SecondaryElementStroke=46,76,105;SliderBackground=80,130,180;SliderProgress=150,200,250;SliderStroke=175,215,255;ToggleBackground=26,44,62;ToggleEnabled=150,200,250;ToggleDisabled=80,105,130;ToggleEnabledStroke=175,215,255;ToggleDisabledStroke=95,125,155;ToggleEnabledOuterStroke=80,130,180;ToggleDisabledOuterStroke=50,75,100;DropdownSelected=42,66,90;DropdownUnselected=30,48,66;InputBackground=30,48,66;InputStroke=80,120,160;PlaceholderColor=150,175,200;"),verde=mkTheme("TextColor=230,255,234;Background=24,54,29;Topbar=34,78,41;Shadow=12,32,15;NotificationBackground=28,60,33;NotificationActionsBackground=170,255,184;TabBackground=40,90,48;TabStroke=60,130,72;TabBackgroundSelected=140,240,157;TabTextColor=215,255,222;SelectedTabTextColor=15,50,21;ElementBackground=32,72,39;ElementBackgroundHover=42,90,50;SecondaryElementBackground=26,62,32;ElementStroke=58,125,69;SecondaryElementStroke=46,105,56;SliderBackground=80,180,97;SliderProgress=150,250,167;SliderStroke=175,255,188;ToggleBackground=26,62,32;ToggleEnabled=150,250,167;ToggleDisabled=80,130,88;ToggleEnabledStroke=175,255,188;ToggleDisabledStroke=95,155,105;ToggleEnabledOuterStroke=80,180,97;ToggleDisabledOuterStroke=50,100,58;DropdownSelected=42,90,50;DropdownUnselected=30,66,36;InputBackground=30,66,36;InputStroke=80,160,93;PlaceholderColor=150,200,158;"),vermelho=mkTheme("TextColor=255,232,230;Background=54,26,24;Topbar=78,38,34;Shadow=32,14,12;NotificationBackground=60,31,28;NotificationActionsBackground=255,177,170;TabBackground=90,44,40;TabStroke=130,66,60;TabBackgroundSelected=240,148,140;TabTextColor=255,218,215;SelectedTabTextColor=50,18,15;ElementBackground=72,35,32;ElementBackgroundHover=90,46,42;SecondaryElementBackground=62,29,26;ElementStroke=125,64,58;SecondaryElementStroke=105,51,46;SliderBackground=180,88,80;SliderProgress=250,158,150;SliderStroke=255,182,175;ToggleBackground=62,29,26;ToggleEnabled=250,158,150;ToggleDisabled=130,84,80;ToggleEnabledStroke=255,182,175;ToggleDisabledStroke=155,100,95;ToggleEnabledOuterStroke=180,88,80;ToggleDisabledOuterStroke=100,54,50;DropdownSelected=90,46,42;DropdownUnselected=66,33,30;InputBackground=66,33,30;InputStroke=160,87,80;PlaceholderColor=200,154,150;")} local TH=THEMES[j.theme]or THEMES.roxo local LG={pt={Movimento="Movimento",Visual="Visual",Protecao="Protecao",Automacao="Automacao",Animacoes="Animacoes",Suporte="Suporte",Config="Config",Velocidade="Velocidade",Pulo="Pulo",VelocidadeVoo="Velocidade voo",Noclip="Noclip",PuloInfinito="Pulo infinito",ESP="ESP",Aimbot="Aimbot",Hitbox="Hitbox",TamanhoHitbox="Tamanho hitbox",AntiTudo="ANTI TUDO",AntiFling="Anti-Fling",AntiSit="Anti-Sit",AntiVoid="Anti-Void",AntiRagdoll="Anti-Ragdoll",Walkfling="Walkfling",FlingJogador="Fling jogador",FlingPH="nome ou parte",ClickTP="Click TP",TPAll="TP All (cliente)",IrAte="Ir ate jogador",IrAtePH="nome ou parte",FullBright="FullBright",AntiAFK="Anti-AFK",RestaurarAnim="Restaurar animacoes",Dono="Dono",Devs="Devs",SuporteT="Suporte",DiscordDonoT="Discord do dono",NovidadesT="Novidades v5",NovidadesVal="Conta gratis: key de 30 minutos no gerador. Conta paga: key de 30 dias (1 key por conta a cada 24h), com uma chancinha de sair uma key PARA SEMPRE. Tem tambem a key de 40 dias e a especial de LANCAMENTO. Sua key: ",ConfirmarKeyT="Confirmar key (ver validade)",ConfirmarKeyPH="cole sua key aqui",CopiarIDBtn="Copiar ID Roblox do SAitama",CopiarDiscordDonoBtn="Copiar Discord do dono",CopiarDiscordCatnapBtn="Copiar Discord Catnap Hub",CopiarUsuarioBtn="Copiar usuario SAitama",ApagarConfigBtn="Apagar configuracoes",ImagemBotaoT="Imagem do botao (link ou ID)",ImagemBotaoPH="link direto ou ID; vazio = padrao",IdiomaT="Idioma",IdiomaDesc="Escolha o idioma do script. O efeito completo aparece ao executar o script de novo.",BtnPT="Portugues",BtnEN="English",BtnES="Espanol",IdiomaSetMsg="Idioma salvo: ",CorT="Cor da interface",CorDesc="Escolha a cor do menu. Aplica agora e fica salva para a proxima vez.",BtnRoxo="Roxo",BtnAzul="Azul",BtnVerde="Verde",BtnVermelho="Vermelho",CorSetMsg="Cor aplicada: ",KeyConfirmadaMsg="Key confirmada: dura ",KeyInvalidaMsg="Key nao reconhecida",Copiado="copiado",TirarFoto="📸 Tirar print",FotoOkMsg="Print tirado (olha a galeria/screenshots do dispositivo)",FotoErroMsg="Nao consegui tirar o print nesse executor"},en={Movimento="Movement",Visual="Visual",Protecao="Protection",Automacao="Automation",Animacoes="Animations",Suporte="Support",Config="Settings",Velocidade="Speed",Pulo="Jump height",VelocidadeVoo="Fly speed",Noclip="Noclip",PuloInfinito="Infinite jump",ESP="ESP",Aimbot="Aimbot",Hitbox="Hitbox",TamanhoHitbox="Hitbox size",AntiTudo="ANTI EVERYTHING",AntiFling="Anti-Fling",AntiSit="Anti-Sit",AntiVoid="Anti-Void",AntiRagdoll="Anti-Ragdoll",Walkfling="Walkfling",FlingJogador="Fling player",FlingPH="name or part",ClickTP="Click TP",TPAll="TP All (client)",IrAte="Go to player",IrAtePH="name or part",FullBright="FullBright",AntiAFK="Anti-AFK",RestaurarAnim="Restore animations",Dono="Owner",Devs="Devs",SuporteT="Support",DiscordDonoT="Owner's Discord",NovidadesT="What's new v5",NovidadesVal="Free account: 30-minute key on the generator. Paid account: 30-day key (1 key per account every 24h), with a tiny chance of a FOREVER key. There is also the 40-day key and the special LAUNCH key. Your key: ",ConfirmarKeyT="Confirm key (check validity)",ConfirmarKeyPH="paste your key here",CopiarIDBtn="Copy SAitama Roblox ID",CopiarDiscordDonoBtn="Copy owner's Discord",CopiarDiscordCatnapBtn="Copy Catnap Hub Discord",CopiarUsuarioBtn="Copy SAitama username",ApagarConfigBtn="Delete settings",ImagemBotaoT="Button image (link or ID)",ImagemBotaoPH="direct link or ID; empty = default",IdiomaT="Language",IdiomaDesc="Choose the script's language. Full effect appears the next time you run the script.",BtnPT="Portugues",BtnEN="English",BtnES="Espanol",IdiomaSetMsg="Language saved: ",CorT="Interface color",CorDesc="Choose the menu color. Applies now and is saved for next time.",BtnRoxo="Purple",BtnAzul="Blue",BtnVerde="Green",BtnVermelho="Red",CorSetMsg="Color applied: ",KeyConfirmadaMsg="Key confirmed: lasts ",KeyInvalidaMsg="Key not recognized",Copiado="copied",TirarFoto="📸 Take screenshot",FotoOkMsg="Screenshot taken (check your device's gallery/screenshots)",FotoErroMsg="Couldn't take a screenshot on this executor"},es={Movimento="Movimiento",Visual="Visual",Protecao="Proteccion",Automacao="Automatizacion",Animacoes="Animaciones",Suporte="Soporte",Config="Config",Velocidade="Velocidad",Pulo="Salto",VelocidadeVoo="Velocidad de vuelo",Noclip="Noclip",PuloInfinito="Salto infinito",ESP="ESP",Aimbot="Aimbot",Hitbox="Hitbox",TamanhoHitbox="Tamano del hitbox",AntiTudo="ANTI TODO",AntiFling="Anti-Fling",AntiSit="Anti-Sit",AntiVoid="Anti-Void",AntiRagdoll="Anti-Ragdoll",Walkfling="Walkfling",FlingJogador="Fling jugador",FlingPH="nombre o parte",ClickTP="Click TP",TPAll="TP All (cliente)",IrAte="Ir hacia jugador",IrAtePH="nombre o parte",FullBright="FullBright",AntiAFK="Anti-AFK",RestaurarAnim="Restaurar animaciones",Dono="Dueno",Devs="Devs",SuporteT="Soporte",DiscordDonoT="Discord del dueno",NovidadesT="Novedades v5",NovidadesVal="Cuenta gratis: key de 30 minutos en el generador. Cuenta paga: key de 30 dias (1 key por cuenta cada 24h), con una chance minima de salir una key PARA SIEMPRE. Tambien esta la key de 40 dias y la especial de LANZAMIENTO. Tu key: ",ConfirmarKeyT="Confirmar key (ver validez)",ConfirmarKeyPH="pega tu key aqui",CopiarIDBtn="Copiar ID de Roblox de SAitama",CopiarDiscordDonoBtn="Copiar Discord del dueno",CopiarDiscordCatnapBtn="Copiar Discord Catnap Hub",CopiarUsuarioBtn="Copiar usuario SAitama",ApagarConfigBtn="Borrar configuraciones",ImagemBotaoT="Imagen del boton (link o ID)",ImagemBotaoPH="link directo o ID; vacio = por defecto",IdiomaT="Idioma",IdiomaDesc="Elige el idioma del script. El efecto completo aparece al ejecutar el script de nuevo.",BtnPT="Portugues",BtnEN="English",BtnES="Espanol",IdiomaSetMsg="Idioma guardado: ",CorT="Color de la interfaz",CorDesc="Elige el color del menu. Se aplica ahora y queda guardado para la proxima vez.",BtnRoxo="Morado",BtnAzul="Azul",BtnVerde="Verde",BtnVermelho="Rojo",CorSetMsg="Color aplicado: ",KeyConfirmadaMsg="Key confirmada: dura ",KeyInvalidaMsg="Key no reconocida",Copiado="copiado",TirarFoto="📸 Tomar captura",FotoOkMsg="Captura tomada (mira la galeria/capturas del dispositivo)",FotoErroMsg="No pude tomar la captura en este executor"}} local LANG=(j.lang and LG[j.lang])and j.lang or"pt" local function tr(k)return(LG[LANG]and LG[LANG][k])or LG.pt[k]or k end
local nf=function(t)pcall(F.Notify,F,{Title="Xghost Universal",Content=t,Duration=3})end
local h=function()local x=p.Character return x and x:FindFirstChildOfClass"Humanoid"end
local r=function()local x=p.Character return x and x:FindFirstChild(HR)end
local q=function(f)for _,x in b:GetPlayers()do if x~=p and x.Character then f(x)end end end
local d=function(x)if x then x:Destroy()end end
local pl=function(a)a=a:lower()for _,x in b:GetPlayers()do if x~=p and x.Character and(x.Name:lower():find(a,1,true)or x.DisplayName:lower():find(a,1,true))then return x end end end
local st=function(on)local u=h()if u then pcall(function()for _,y in ipairs{HS.Seated,HS.Ragdoll,HS.FallingDown}do u:SetStateEnabled(y,not on)end end)end end
local fg=function(a)local x,o=pl(a),r()if not(x and o)then nf"jogador nao encontrado"return end local home=o.CFrame s.fg=true task.spawn(function()local t0=os.clock()while os.clock()-t0<2 do local y=x.Character and x.Character:FindFirstChild(HR)if not(y and o.Parent)then break end o.CFrame=y.CFrame o.AssemblyLinearVelocity=z(1e6,1e6,1e6)o.AssemblyAngularVelocity=z(1e6,1e6,1e6)R.Heartbeat:Wait()end o.AssemblyLinearVelocity=Z o.AssemblyAngularVelocity=Z o.CFrame=home s.fg=nil end)end
task.spawn(function()while true do R.Heartbeat:Wait()if s.wf then local o=r()if o then local v=o.AssemblyLinearVelocity o.AssemblyLinearVelocity=v*1e4+z(0,1e4,0)R.RenderStepped:Wait()o.AssemblyLinearVelocity=v end end end end)
R.Heartbeat:Connect(function()local u,o,m=h(),r(),w.CurrentCamera if not(u and o)then return end
if s.sp then u.WalkSpeed=s.spv end
if s.jp then u.UseJumpPower=true u.JumpPower=s.jpv end
if s.as then u.Sit=false end
if s.af and not s.fl and not s.wf and not s.fg and(o.AssemblyLinearVelocity.Magnitude>120 or o.AssemblyAngularVelocity.Magnitude>40)then o.AssemblyLinearVelocity=Z o.AssemblyAngularVelocity=Z end
if s.fl then if not(s.bv and s.bv.Parent==o)then d(s.bv)d(s.bg)s.bv=I("BodyVelocity",o)s.bv.MaxForce=z(9e9,9e9,9e9)s.bg=I("BodyGyro",o)s.bg.MaxTorque=z(9e9,9e9,9e9)s.bg.P=9e4 end local f=m.CFrame local l=f:VectorToObjectSpace(u.MoveDirection)local y=(U:IsKeyDown(Enum.KeyCode.E)and 1 or 0)-(U:IsKeyDown(Enum.KeyCode.Q)and 1 or 0)s.bv.Velocity=(f.LookVector*-l.Z+f.RightVector*l.X+z(0,y,0))*s.fv s.bg.CFrame=f elseif s.bv then d(s.bv)d(s.bg)s.bv,s.bg=nil,nil end
if s.hb then q(function(x)local y=x.Character:FindFirstChild(HR)if y then y.Size=z(s.hv,s.hv,s.hv)y.Transparency=.5 y.CanCollide=false end end)end
if s.fb then L.Brightness=2 L.FogEnd=9e9 L.GlobalShadows=false L.Ambient=Color3.new(1,1,1)L.OutdoorAmbient=Color3.new(1,1,1)end
if s.es then q(function(x)local y=x.Character:FindFirstChild(HR)local f=s.e[x]if y and not(f and f[1].Adornee==y)then d(f and f[1])d(f and f[2])local a=I("BoxHandleAdornment",C)a.Adornee=y a.Size=z(4,6,1)a.AlwaysOnTop=true a.ZIndex=1 a.Transparency=.6 a.Color3=Color3.new(1,0,0)local bb=I("BillboardGui",C)bb.Adornee=y bb.Size=UDim2.new(0,80,0,14)bb.AlwaysOnTop=true bb.StudsOffset=z(0,4,0)local tl=I("TextLabel",bb)tl.Size=UDim2.new(1,0,1,0)tl.BackgroundTransparency=1 tl.TextColor3=Color3.new(1,1,1)tl.TextScaled=true tl.Text=x.Name s.e[x]={a,bb}end end)end
if s.av then local y=w.FallenPartsDestroyHeight+60 if o.Position.Y>y and u.FloorMaterial~=Enum.Material.Air then s.ls=o.CFrame elseif o.Position.Y<y and s.ls then o.CFrame=s.ls+z(0,4,0)o.AssemblyLinearVelocity=Z end end
if s.ar then local t0=u:GetState()if t0==HS.Ragdoll or t0==HS.FallingDown then u:ChangeState(HS.GettingUp)end u.PlatformStand=false end
if s.ta then local i0=0 q(function(x)local y=x.Character:FindFirstChild(HR)if y then i0=i0+1 y.CFrame=o.CFrame*CFrame.new((i0-1)%5*4-8,0,-6-math.floor((i0-1)/5)*4)end end)end
end)
R.Stepped:Connect(function()if s.nc and p.Character then for _,x in p.Character:GetDescendants()do if x:IsA"BasePart"then x.CanCollide=false end end end end)
R:BindToRenderStep("xvaim",Enum.RenderPriority.Camera.Value+1,function()if not s.am then return end local m=w.CurrentCamera local c0,bt,bd=m.ViewportSize/2,nil,9e9 q(function(x)local hd,hm=x.Character:FindFirstChild"Head",x.Character:FindFirstChildOfClass"Humanoid"if hd and hm and hm.Health>0 then local v,on=m:WorldToViewportPoint(hd.Position)if on then local dd=(Vector2.new(v.X,v.Y)-c0).Magnitude if dd<bd then bt,bd=hd,dd end end end end)if bt then m.CFrame=m.CFrame:Lerp(CFrame.lookAt(m.CFrame.Position,bt.Position),.35)end end)
U.JumpRequest:Connect(function()if s.ij then local u=h()if u then u:ChangeState(HS.Jumping)end end end)
U.InputBegan:Connect(function(i,gp)if s.tp and not gp and(i.UserInputType==UT.MouseButton1 or i.UserInputType==UT.Touch)then local m,o=w.CurrentCamera,r()if o then local y=m:ScreenPointToRay(i.Position.X,i.Position.Y)local rp=RaycastParams.new()rp.FilterDescendantsInstances={p.Character}local x=w:Raycast(y.Origin,y.Direction*1e3,rp)if x then o.CFrame=CFrame.new(x.Position+z(0,3,0))end end end end)
b.PlayerRemoving:Connect(function(x)local f=s.e[x]if f then d(f[1])d(f[2])s.e[x]=nil end end)
local AN={idle={"idle","Animation1"},idle2={"idle","Animation2"},walk={"walk","WalkAnim"},run={"run","RunAnim"},jump={"jump","JumpAnim"},fall={"fall","FallAnim"},climb={"climb","ClimbAnim"},swim={"swim","Swim"}}
s.an,s.oa={},{}
local sa=function(k,id,raw)local a=p.Character and p.Character:FindFirstChild"Animate"local t=AN[k]local o=a and a:FindFirstChild(t[1])o=o and o:FindFirstChild(t[2])if not o then return end if not s.oa[k]then s.oa[k]=o.AnimationId end o.AnimationId=raw and id or"rbxassetid://"..id end
local ra=function()local c=p.Character local a=c and c:FindFirstChild"Animate"local u=h()if not(a and u)then return end for _,t in ipairs(u:GetPlayingAnimationTracks())do t:Stop()end a.Disabled=true task.wait()a.Disabled=false end
local an=function(m)for k,v in pairs(m)do s.an[k]=v sa(k,v)end ra()end
p.CharacterAdded:Connect(function()task.wait(1.5)if next(s.an)then an(s.an)end end)
local PK={Ninja={idle=656117400,idle2=656118341,walk=656121766,run=656118852,jump=656117878,fall=656115606,climb=656114359,swim=656119721},Zombie={idle=616158929,idle2=616160636,walk=616168032,run=616163682,jump=616161997,fall=616157476,climb=616156119,swim=616165109}}
local FOREVER=9e9*1e12*365*86400 local DLs={pt={[1800]="30 minutos",[3600]="1 hora",[2592000]="30 dias",[3456000]="40 dias",[FOREVER]="PARA SEMPRE (Lancamento/Sorte grande)"},en={[1800]="30 minutes",[3600]="1 hour",[2592000]="30 days",[3456000]="40 days",[FOREVER]="FOREVER (Launch key/jackpot)"},es={[1800]="30 minutos",[3600]="1 hora",[2592000]="30 dias",[3456000]="40 dias",[FOREVER]="PARA SIEMPRE (Lanzamiento/suerte)"}} local DL=DLs.pt
local KD={["XVD-UUW6-GMJY"]=1800,["XVD-72KN-ARL9"]=1800,["XVD-63X1-HXPP"]=1800,["XVD-1IFY-TKLY"]=1800,["XVD-MXZB-2L1Z"]=1800,["XVD-1OTG-P972"]=1800,["XVD-OR21-G91A"]=1800,["XVD-I1OY-ACYT"]=1800,["XVD-Z9SQ-SXTR"]=1800,["XVD-TLL0-93D8"]=1800,["XVD-XWQA-R8BD"]=1800,["XVD-B638-2DHC"]=1800,["XVD-AQOM-VKAD"]=1800,["XVD-2EW5-L9LZ"]=1800,["XVD-6JIX-I9ZH"]=1800,["XVD-WE1A-GODT"]=1800,["XVD-1UNE-E9S6"]=1800,["XVD-5YMK-SDAB"]=1800,["XVD-4G3A-FFI5"]=1800,["XVD-M6XM-Y9DY"]=1800,["XVD-4BA7-GU72"]=1800,["XVD-SAYD-TVBZ"]=1800,["XVD-KPXB-3WGD"]=1800,["XVD-5OSX-BGVK"]=1800,["XVD-TTOU-NSK6"]=1800,["XVD-N7VV-AKZZ"]=1800,["XVD-RM8S-69NJ"]=1800,["XVD-CTEZ-47S2"]=1800,["XVD-261C-YHYX"]=1800,["XVD-2QWJ-WHX1"]=1800,["XVD-PBZW-780D"]=1800,["XVD-EG32-IIML"]=1800,["XVD-OIM1-DVYL"]=1800,["XVD-0W8J-AIEA"]=1800,["XVD-OBJ3-9R14"]=1800,["XVD-HOPN-7PYS"]=1800,["XVD-L10W-CGNB"]=1800,["XVD-B4SE-UNDA"]=1800,["XVD-SA4Z-852X"]=1800,["XVD-IDV6-SGKY"]=1800,["XVD-F7WY-ZW52"]=1800,["XVD-OU55-9O93"]=1800,["XVD-5NSF-79M5"]=1800,["XVD-98TV-J3WG"]=1800,["XVD-UN5H-3910"]=1800,["XVD-QI8A-NLQ9"]=1800,["XVD-8LR0-68X6"]=1800,["XVD-ESXT-WGAJ"]=1800,["XVD-FW0S-BI3M"]=1800,["XVD-PKNS-HR3G"]=1800,["XVD-40WQ-ADVS"]=2592000,["XVD-VXU5-ABKX"]=2592000,["XVD-BH9W-SJBV"]=2592000,["XVD-TLRC-SPM5"]=2592000,["XVD-S4NA-2F0I"]=2592000,["XVD-QEN6-1P1D"]=2592000,["XVD-TX3J-7PD9"]=2592000,["XVD-KQ6C-O4T8"]=2592000,["XVD-HRP0-DYF4"]=2592000,["XVD-BV1M-DS5E"]=2592000,["XVD-FT2I-KLCX"]=2592000,["XVD-54MJ-EKLD"]=2592000,["XVD-NAQ9-LKZD"]=2592000,["XVD-YGC6-7HSB"]=2592000,["XVD-NCP3-G4NY"]=2592000,["XVD-9CVM-QFLX"]=2592000,["XVD-N9E5-Q2BT"]=2592000,["XVD-3HQ4-CO3J"]=2592000,["XVD-X8SB-5ARC"]=2592000,["XVD-BM10-WE17"]=2592000,["XVD-H1DQ-H1QY"]=2592000,["XVD-G4R2-NAPY"]=2592000,["XVD-1XWC-UJSN"]=2592000,["XVD-12LW-Q52X"]=2592000,["XVD-1M30-LGIJ"]=2592000,["XVD-VEZ6-KFGK"]=2592000,["XVD-SGDA-ZU2Z"]=2592000,["XVD-YIZU-H0HG"]=2592000,["XVD-GE52-6QQ4"]=2592000,["XVD-5K62-DP74"]=2592000,["XVD-X4IU-HCRH"]=2592000,["XVD-LKBI-IPHL"]=2592000,["XVD-SM0R-C59F"]=2592000,["XVD-PFA5-DAZ6"]=2592000,["XVD-U8E3-GSHD"]=2592000,["XVD-Y1J2-OQB5"]=2592000,["XVD-SRTJ-33OK"]=2592000,["XVD-SAPS-KLOI"]=2592000,["XVD-7ZWO-RS8I"]=2592000,["XVD-EB0Q-8OCL"]=2592000,["XVD-8EF5-6NJR"]=2592000,["XVD-88RY-GS2P"]=2592000,["XVD-JR5K-RD0Q"]=2592000,["XVD-PCDD-F8Q1"]=2592000,["XVD-NJRI-TAS5"]=2592000,["XVD-HHXP-QKNT"]=2592000,["XVD-D6L4-KZN1"]=2592000,["XVD-Q5FL-1EBG"]=2592000,["XVD-UMAY-69CJ"]=2592000,["XVD-1J7Z-ZE2X"]=2592000,["XVD-LANCAMENTO-PT"]=FOREVER,["XVD-LAUNCH-EN"]=FOREVER,["XVD-29DAYS-40DAYS-GHHA"]=3456000,["XVD-GGNEW-GGNEW"]=FOREVER,["XVD-SORTE-GRANDE"]=FOREVER}
local KLIST={}for k in pairs(KD)do KLIST[#KLIST+1]=k end
local o=I("TextButton")o.Text="x"o.Size=UDim2.new(0,44,0,44)o.Position=UDim2.new(0,12,.4,0)o.BackgroundColor3=rg(190,150,250)o.TextColor3=rg(30,15,50)o.Font=Enum.Font.GothamBold o.TextSize=20 o.Parent=gethui and gethui()or C
I("UICorner",o).CornerRadius=UDim.new(1,0)
local im=I("ImageLabel",o)im.Size=UDim2.new(1,0,1,0)im.BackgroundTransparency=1 im.ScaleType=Enum.ScaleType.Crop im.Visible=false im.Active=false I("UICorner",im).CornerRadius=UDim.new(1,0)
local ti=function(u)u=(u or""):gsub("^%s+",""):gsub("%s+$","")j.img=u~=""and u or nil sv()if u==""then im.Visible=false o.Text="x"return end local src=u if tonumber(u)then src="rbxassetid://"..u else local ok,dd=pcall(function()return g:HttpGet(u)end)if not ok or#dd<100 then nf"falha ao baixar imagem"return end local ok2,res=pcall(function()local f="xv_"..#dd..".png"writefile(f,dd)return getcustomasset(f)end)if not ok2 then nf"sem getcustomasset"return end src=res end im.Image=src im.Visible=true o.Text=""end
if j.img then task.spawn(ti,j.img)end
local on,dr,sp,so,mv=true
local gu=function()for _,x in ipairs{gethui and gethui()or C,C,p:FindFirstChild"PlayerGui"}do local y=x and x:FindFirstChild"Rayfield"if y then return y end end end
o.InputBegan:Connect(function(i)if i.UserInputType==UT.MouseButton1 or i.UserInputType==UT.Touch then dr,sp,so,mv=true,i.Position,o.Position,false end end)
U.InputChanged:Connect(function(i)if dr and(i.UserInputType==UT.MouseMovement or i.UserInputType==UT.Touch)then local dl=i.Position-sp if dl.Magnitude>6 then mv=true end if mv then o.Position=UDim2.new(so.X.Scale,so.X.Offset+dl.X,so.Y.Scale,so.Y.Offset+dl.Y)end end end)
U.InputEnded:Connect(function(i)if dr and(i.UserInputType==UT.MouseButton1 or i.UserInputType==UT.Touch)then dr=false if not mv then on=not on local y=gu()if y then y.Enabled=on end end end end)
local okUI,errUI=pcall(function()
local W=F:CreateWindow({Name="Xghost Universal",LoadingTitle="Xghost Universal",LoadingSubtitle="v6",ConfigurationSaving={Enabled=false},Discord={Enabled=false},KeySystem=true,KeySettings={Title="Xghost Universal",Subtitle="Key",Note="Pegue sua key no Discord: "..D1,FileName="xv"..os.time(),SaveKey=false,GrabKeyFromSite=false,Key=KLIST},Theme=TH})local tg=function(T,a,y,f)local ini=j.t[y]==true if ini then s[y]=true end T:CreateToggle({Name=a,CurrentValue=ini,Callback=function(v)s[y]=v j.t[y]=v or nil sv()if f then f(v)end end})if ini and f then pcall(f,true)end end local sl=function(T,a,y,lo,hi)T:CreateSlider({Name=a,Range={lo,hi},Increment=1,CurrentValue=s[y],Callback=function(v)s[y]=v j.v[y]=v sv()end})end local bt=function(T,a,f)T:CreateButton({Name=a,Callback=f})end local ip=function(T,a,ph,f)T:CreateInput({Name=a,PlaceholderText=ph,RemoveTextAfterFocusLost=false,Callback=function(v)if v~=""then f(v)end end})end local ct=function(k)return W:CreateTab(k,4483362458)end local T1,T2,T3,T4,T5,T6,T7,T8,T9=ct(tr"Movimento"),ct(tr"Visual"),ct(tr"Protecao"),ct(tr"Automacao"),ct(tr"Animacoes"),ct(tr"Suporte"),ct(tr"Config"),ct("Anti-Lag"),ct("MM2")
tg(T1,"WalkSpeed","sp",function(v)if not v then local u=h()if u then u.WalkSpeed=16 end end end)sl(T1,tr"Velocidade","spv",16,300)tg(T1,"JumpPower","jp",function(v)if not v then local u=h()if u then u.JumpPower=50 end end end)sl(T1,tr"Pulo","jpv",50,300)tg(T1,tr"Fly","fl")sl(T1,tr"VelocidadeVoo","fv",10,300)tg(T1,tr"Noclip","nc")tg(T1,tr"PuloInfinito","ij")
tg(T2,tr"ESP","es",function(v)if not v then for _,x in pairs(s.e)do d(x[1])d(x[2])end s.e={}end end)tg(T2,tr"Aimbot","am")tg(T2,tr"Hitbox","hb",function(v)if not v then q(function(x)local y=x.Character:FindFirstChild(HR)if y then y.Size=z(2,2,1)y.Transparency=1 end end)end end)sl(T2,tr"TamanhoHitbox","hv",2,50)
tg(T3,tr"AntiTudo","aa",function(v)s.af,s.as,s.av,s.ar=v,v,v,v st(v)end)tg(T3,tr"AntiFling","af")tg(T3,tr"AntiSit","as",st)tg(T3,tr"AntiVoid","av")tg(T3,tr"AntiRagdoll","ar",st)
tg(T4,tr"Walkfling","wf")ip(T4,tr"FlingJogador",tr"FlingPH",fg)tg(T4,tr"ClickTP","tp")tg(T4,tr"TPAll","ta")ip(T4,tr"IrAte",tr"IrAtePH",function(v)local x,o=pl(v),r()local y=x and x.Character:FindFirstChild(HR)if o and y then o.CFrame=y.CFrame*CFrame.new(0,0,3)end end)tg(T4,tr"FullBright","fb")bt(T4,tr"AntiAFK",function()pcall(function()for _,x in getconnections(p.Idled)do x:Disable()end end)local v=e"VirtualUser"p.Idled:Connect(function()v:CaptureController()v:ClickButton2(Vector2.new())end)end)
for n0,m in pairs(PK)do bt(T5,"Pacote "..n0,function()an(m)end)end bt(T5,tr"RestaurarAnim",function()for k,v in pairs(s.oa)do sa(k,v,true)end s.an={}ra()end)local cp=function(t)nf(pcall(setclipboard,t)and tr"Copiado"or t)end
local function fmtrem(rr)local D=DLs[LANG]or DLs.pt if not rr then return LANG=="en"and"no key confirmed yet"or(LANG=="es"and"ninguna key confirmada aun"or"nenhuma key confirmada ainda")end if rr>1e15 then return D[FOREVER]or"FOREVER"end if rr<=0 then return LANG=="en"and"expired"or"expirada"end local dd=math.floor(rr/86400)local hh=math.floor((rr%86400)/3600)local mm=math.floor((rr%3600)/60)local u1,u2,u3=LANG=="en"and"d "or"d ",LANG=="en"and"h "or"h ",LANG=="en"and" min left"or" min restantes"local suf=LANG=="en"and" left"or" restantes" if dd>0 then return dd..u1..hh..u2..suf elseif hh>0 then return hh..u2..mm.."m"..suf else return mm..u3 end end
local rem=j.keyexp and(j.keyexp-os.time())
T6:CreateParagraph({Title=tr"Dono",Content="bruxokamado"})T6:CreateParagraph({Title=tr"Devs",Content="bruxokamado e Claude (Anthropic)"})T6:CreateParagraph({Title=tr"SuporteT",Content="Catnap Hub\n"..D2.."\n"..DC.."\nID Roblox: 8710564279"})T6:CreateParagraph({Title=tr"DiscordDonoT",Content=D1})T6:CreateParagraph({Title=tr"NovidadesT",Content=tr"NovidadesVal"..fmtrem(rem)})
ip(T6,tr"ConfirmarKeyT",tr"ConfirmarKeyPH",function(v)local dd=KD[v]if dd then j.keyv=v j.keyexp=(dd>=FOREVER and dd or os.time()+dd)sv()nf(tr"KeyConfirmadaMsg"..((DLs[LANG]or DLs.pt)[dd]or"?"))else nf(tr"KeyInvalidaMsg")end end)bt(T6,tr"CopiarIDBtn",function()cp("8710564279")end)bt(T6,tr"CopiarDiscordDonoBtn",function()cp(D1)end)bt(T6,tr"CopiarDiscordCatnapBtn",function()cp(D2)end)bt(T6,tr"CopiarUsuarioBtn",function()cp(DC)end)bt(T6,tr"ApagarConfigBtn",function()j.t,j.v,j.img={},{},nil pcall(delfile,CF)nf"OK"end)
bt(T7,tr"TirarFoto",function()local ok=pcall(function()e"StarterGui":TakeScreenshot()end)nf(ok and tr"FotoOkMsg"or tr"FotoErroMsg")end)
T7:CreateParagraph({Title=tr"IdiomaT",Content=tr"IdiomaDesc"})bt(T7,tr"BtnPT",function()j.lang="pt"sv()nf(tr"IdiomaSetMsg".."Portugues")end)bt(T7,tr"BtnEN",function()j.lang="en"sv()nf(tr"IdiomaSetMsg"..""..  "English")end)bt(T7,tr"BtnES",function()j.lang="es"sv()nf(tr"IdiomaSetMsg"..""..  "Espanol")end)
T7:CreateParagraph({Title=tr"CorT",Content=tr"CorDesc"})bt(T7,"🟪 "..tr"BtnRoxo",function()j.theme="roxo"sv()pcall(function()F:ChangeTheme(THEMES.roxo)end)nf(tr"CorSetMsg"..tr"BtnRoxo")end)bt(T7,"🟦 "..tr"BtnAzul",function()j.theme="azul"sv()pcall(function()F:ChangeTheme(THEMES.azul)end)nf(tr"CorSetMsg"..tr"BtnAzul")end)bt(T7,"🟩 "..tr"BtnVerde",function()j.theme="verde"sv()pcall(function()F:ChangeTheme(THEMES.verde)end)nf(tr"CorSetMsg"..tr"BtnVerde")end)bt(T7,"🟥 "..tr"BtnVermelho",function()j.theme="vermelho"sv()pcall(function()F:ChangeTheme(THEMES.vermelho)end)nf(tr"CorSetMsg"..tr"BtnVermelho")end)
ip(T6,tr"ImagemBotaoT",tr"ImagemBotaoPH",ti)
local alApply=function()for _,x in ipairs(w:GetDescendants())do local cn=x.ClassName if s.alpart and(cn=="ParticleEmitter"or cn=="Trail"or cn=="Beam"or cn=="Fire"or cn=="Smoke"or cn=="Sparkles")then pcall(function()x.Enabled=false end)end if s.allight and(cn=="PointLight"or cn=="SpotLight"or cn=="SurfaceLight")then pcall(function()x.Enabled=false end)end if s.alsound and cn=="Sound"then pcall(function()x.Volume=0 end)end end end
w.DescendantAdded:Connect(function()if s.alpart or s.allight or s.alsound then task.wait()pcall(alApply)end end)
task.spawn(function()while true do task.wait(3)if s.alpart or s.allight or s.alsound then pcall(alApply)end end end)
local function alUndo(cn0)for _,x in ipairs(w:GetDescendants())do local cn=x.ClassName if cn==cn0 then pcall(function()if cn=="Sound"then x.Volume=.5 else x.Enabled=true end end)end end end
tg(T8,"Qualidade grafica minima","alq",function(v)pcall(function()settings().Rendering.QualityLevel=v and Enum.QualityLevel.Level01 or Enum.QualityLevel.Automatic end)end)
tg(T8,"Desligar sombras","alsh",function(v)pcall(function()L.GlobalShadows=not v end)end)
tg(T8,"Desligar neblina/distancia de neblina","alfog",function(v)pcall(function()if v then s.alfogv=L.FogEnd L.FogEnd=1e9 else L.FogEnd=s.alfogv or 1e4 end end)end)
tg(T8,"Desligar particulas/trilhas/fogo/fumaca","alpart",function(v)if v then pcall(alApply)else alUndo"ParticleEmitter"alUndo"Trail"alUndo"Beam"alUndo"Fire"alUndo"Smoke"alUndo"Sparkles"end end)
tg(T8,"Desligar luzes extras (point/spot/surface)","allight",function(v)if v then pcall(alApply)else alUndo"PointLight"alUndo"SpotLight"alUndo"SurfaceLight"end end)
tg(T8,"Desligar som ambiente/efeitos","alsound",function(v)if v then pcall(alApply)else alUndo"Sound"end end)
tg(T8,"Desligar efeitos de pos-processamento (blur/bloom/etc)","alpost",function(v)for _,x in ipairs(L:GetChildren())do if x:IsA"PostEffect"then pcall(function()x.Enabled=not v end)end end end)
tg(T8,"Reduzir distancia de streaming (carrega menos mapa)","alstream",function(v)pcall(function()w.StreamingEnabled=true w.StreamingTargetRadius=v and 128 or 1024 w.StreamingMinRadius=v and 64 or 128 end)end)
tg(T8,"Desligar texturas/decalques","aldecal",function(v)for _,x in ipairs(w:GetDescendants())do if x:IsA"Decal"or x:IsA"Texture"then pcall(function()x.Transparency=v and 1 or 0 end)end end end)
tg(T8,"Congelar animacoes de outros jogadores","alanim",function(v)q(function(x)local u=x.Character and x.Character:FindFirstChildOfClass"Humanoid"if u then pcall(function()u.AnimatorThrottling=v and Enum.AnimatorThrottlingMode.Disabled or Enum.AnimatorThrottlingMode.Default end)end end)end)
local function alHideOthers(v)q(function(x)local c=x.Character if c then for _,part in ipairs(c:GetDescendants())do if part:IsA"BasePart"then pcall(function()part.LocalTransparencyModifier=v and 1 or 0 end)elseif part:IsA"Decal"then pcall(function()part.Transparency=v and 1 or 0 end)end end end end)end
tg(T8,"Esconder outros personagens (so o seu fica visivel)","alho",alHideOthers)
task.spawn(function()while true do task.wait(2)if s.alho then pcall(alHideOthers,true)end end end)
bt(T8,"Modo baixo consumo (liga tudo de uma vez)",function()pcall(function()settings().Rendering.QualityLevel=Enum.QualityLevel.Level01 end)pcall(function()L.GlobalShadows=false end)s.alpart,j.t.alpart=true,true s.allight,j.t.allight=true,true s.alsound,j.t.alsound=true,true pcall(alApply)for _,x in ipairs(L:GetChildren())do if x:IsA"PostEffect"then pcall(function()x.Enabled=false end)end end pcall(function()w.StreamingEnabled=true w.StreamingTargetRadius=128 w.StreamingMinRadius=64 end)sv()nf"Modo baixo consumo ativado"end)
bt(T8,"Restaurar tudo (desliga anti-lag)",function()s.alpart,s.allight,s.alsound=false,false,false j.t.alpart,j.t.allight,j.t.alsound=nil,nil,nil pcall(function()settings().Rendering.QualityLevel=Enum.QualityLevel.Automatic end)pcall(function()L.GlobalShadows=true end)alUndo"ParticleEmitter"alUndo"Trail"alUndo"Beam"alUndo"Fire"alUndo"Smoke"alUndo"Sparkles"alUndo"PointLight"alUndo"SpotLight"alUndo"SurfaceLight"alUndo"Sound"for _,x in ipairs(L:GetChildren())do if x:IsA"PostEffect"then pcall(function()x.Enabled=true end)end end pcall(function()w.StreamingTargetRadius=1024 w.StreamingMinRadius=128 end)sv()nf"Restaurado"end)
-- ===== MM2 (Murder Mystery 2) =====
-- Baseado no time (Team) de cada jogador (Inocente/Sheriff/Assassino), que e
-- como o MM2 identifica os papeis. As funcoes de TP ate faca/arma/moeda
-- procuram pelo NOME da parte/ferramenta no mapa (Knife/Gun/Coin) -- se o
-- MM2 tiver mudado esses nomes numa atualizacao, essas 3 especificas podem
-- nao achar nada (mostra aviso, nao quebra o resto do script).
local mm2E={}
local function mm2Color(tm)if tm=="Murderer"then return Color3.fromRGB(255,60,60)elseif tm=="Sheriff"then return Color3.fromRGB(70,140,255)else return Color3.fromRGB(80,220,120)end end
local function mm2Clear()for _,f in pairs(mm2E)do d(f[1])d(f[2])end mm2E={}end
local function mm2Apply()for _,x in ipairs(b:GetPlayers())do if x~=p and x.Character then local tm=x.Team and x.Team.Name or"?"if(s.mm2only=="murderer"and tm~="Murderer")or(s.mm2only=="sheriff"and tm~="Sheriff")then local f=mm2E[x]if f then d(f[1])d(f[2])mm2E[x]=nil end else local y=x.Character:FindFirstChild(HR)local f=mm2E[x]if y and not(f and f[1].Adornee==y)then d(f and f[1])d(f and f[2])local a=I("BoxHandleAdornment",C)a.Adornee=y a.Size=z(4,6,1)a.AlwaysOnTop=true a.ZIndex=1 a.Transparency=.5 a.Color3=mm2Color(tm)local bbg=I("BillboardGui",C)bbg.Adornee=y bbg.Size=UDim2.new(0,110,0,16)bbg.AlwaysOnTop=true bbg.StudsOffset=z(0,4,0)local tl=I("TextLabel",bbg)tl.Size=UDim2.new(1,0,1,0)tl.BackgroundTransparency=1 tl.TextColor3=Color3.new(1,1,1)tl.TextScaled=true tl.Text=x.Name.." ["..tm.."]"mm2E[x]={a,bbg}end end end end end
tg(T9,"ESP por time (vermelho=assassino, azul=sheriff, verde=inocente)","mm2esp",function(v)if not v then mm2Clear()end end)
bt(T9,"ESP so do assassino",function()s.mm2only="murderer"mm2Clear()nf"ESP filtrado: so assassino"end)
bt(T9,"ESP so do sheriff",function()s.mm2only="sheriff"mm2Clear()nf"ESP filtrado: so sheriff"end)
bt(T9,"ESP de todo mundo de novo",function()s.mm2only=nil mm2Clear()nf"ESP normal"end)
task.spawn(function()while true do R.Heartbeat:Wait()if s.mm2esp then pcall(mm2Apply)end end end)
b.PlayerRemoving:Connect(function(x)local f=mm2E[x]if f then d(f[1])d(f[2])mm2E[x]=nil end end)
p:GetPropertyChangedSignal"Team":Connect(function()if s.mm2rolenotify then nf("Seu papel agora: "..(p.Team and p.Team.Name or"?"))end end)
tg(T9,"Avisar quando meu papel mudar","mm2rolenotify")
task.spawn(function()while true do task.wait(1)if s.mm2radar then local o=r()if o then for _,x in ipairs(b:GetPlayers())do if x~=p and x.Team and x.Team.Name=="Murderer"and x.Character then local hd=x.Character:FindFirstChild(HR)if hd then local dd=(hd.Position-o.Position).Magnitude if dd<30 then nf("⚠️ Assassino por perto! ("..math.floor(dd).." studs)")end end end end end end end end)
tg(T9,"Radar de assassino (avisa quando perto)","mm2radar")
bt(T9,"TP ate a faca (se tiver caida no mapa)",function()local k=w:FindFirstChild("Knife",true)local o=r()if not o then return end if k and k:IsA"BasePart"then o.CFrame=k.CFrame+z(0,3,0)elseif k and k.PrimaryPart then o.CFrame=k.PrimaryPart.CFrame+z(0,3,0)else nf"Faca nao encontrada no mapa agora"end end)
bt(T9,"TP ate a arma do sheriff (se tiver caida)",function()local k=w:FindFirstChild("Gun",true)local o=r()if not o then return end if k and k:IsA"BasePart"then o.CFrame=k.CFrame+z(0,3,0)elseif k and k.PrimaryPart then o.CFrame=k.PrimaryPart.CFrame+z(0,3,0)else nf"Arma nao encontrada no mapa agora"end end)
local function mm2Coins()local l={}for _,x in ipairs(w:GetDescendants())do if x:IsA"BasePart"and x.Name:lower():find("coin",1,true)then l[#l+1]=x end end return l end
bt(T9,"TP ate a moeda mais perto",function()local o=r()if not o then return end local best,bd for _,cn in ipairs(mm2Coins())do local dd=(cn.Position-o.Position).Magnitude if not bd or dd<bd then best,bd=cn,dd end end if best then o.CFrame=best.CFrame+z(0,2,0)else nf"Nenhuma moeda encontrada perto"end end)
tg(T9,"Ima de moedas (puxa moedas proximas ate voce -- so funciona se a parte for do cliente)","mm2magnet")
task.spawn(function()while true do task.wait(.5)if s.mm2magnet then local o=r()if o then for _,cn in ipairs(mm2Coins())do pcall(function()if(cn.Position-o.Position).Magnitude<40 then cn.CFrame=CFrame.new(o.Position)end end)end end end end end)
bt(T9,"Contar jogadores por time agora",function()local c={Innocent=0,Sheriff=0,Murderer=0}for _,x in ipairs(b:GetPlayers())do local tm=x.Team and x.Team.Name if tm and c[tm]~=nil then c[tm]=c[tm]+1 end end nf("Inocentes: "..c.Innocent.." | Sheriff: "..c.Sheriff.." | Assassino: "..c.Murderer)end)
T9:CreateParagraph({Title="Dica",Content="O ESP e o radar usam o Time (Team) de cada jogador pra saber quem e assassino/sheriff -- igual o placar do MM2 ja mostra. Se a faca/arma/moeda nao forem encontradas, pode ser que o MM2 tenha mudado o nome delas numa atualizacao -- avisa que eu ajusto."})
end)
if not okUI then SC("Erro no menu (delta/rayfield atualizou?): "..tostring(errUI):sub(1,90))end
