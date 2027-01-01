#!/usr/bin/env bash
# ============================================================
# Publica la web de Fenix Advisor (advisor.fenixia.tech).
#
# La web NO la sirve GitHub Pages: la sirve un nginx en el servidor. Este
# script, lanzado desde un Mac con acceso SSH al servidor:
#   1. localiza el nginx que sirve advisor.fenixia.tech y su carpeta
#      (nginx instalado en el sistema o dentro de un contenedor Docker),
#   2. enseña lo que va a hacer y pide confirmación,
#   3. hace copia de seguridad de la web actual en /var/backups,
#   4. copia la web nueva y comprueba que ya se sirve.
# No toca la configuración de nginx: si el HTML sale con caché larga, lo avisa.
#
# Uso:
#   ./publicar.sh               # comprobar, confirmar y publicar
#   ./publicar.sh --comprobar   # solo localizar y enseñar, sin publicar
#   PUBLICAR_SERVIDOR=usuario@host ./publicar.sh   # otro servidor
# ============================================================
set -euo pipefail

SERVIDOR="${PUBLICAR_SERVIDOR:-debian@91.134.43.229}"
DOMINIO="advisor.fenixia.tech"
DIR="$(cd "$(dirname "$0")" && pwd)"
SOLO_COMPROBAR=0
[ "${1:-}" = "--comprobar" ] && SOLO_COMPROBAR=1

VERDE='\033[0;32m'; ROJO='\033[0;31m'; NC='\033[0m'
ok()    { echo -e "${VERDE}[OK]${NC} $*"; }
error() { echo -e "${ROJO}[ERROR]${NC} $*" >&2; }

# Ficheros que forman la web (nada de .git, CNAME ni este script).
FICHEROS="index.html presentacion.html aviso-legal.html captura.jpg captura-900.jpg familia.css favicon.ico logo.png fenix.png apple-touch-icon.png fonts screenshots clip.mp4 clip.jpg llms.txt robots.txt sitemap.xml 478d2aae6ef67c9fc6b817d9e85597db.txt"
for f in $FICHEROS; do
  [ -e "$DIR/$f" ] || { error "Falta $f en $DIR"; exit 1; }
done
grep -q "¿Qué dice tu convenio?" "$DIR/index.html" || { error "index.html no es la versión nueva. Haz git pull."; exit 1; }

echo "Buscando qué nginx sirve $DOMINIO en $SERVIDOR ..."
INFO="$(ssh "$SERVIDOR" "sudo python3 - '$DOMINIO'" <<'PY'
import json, re, subprocess, sys
dominio = sys.argv[1]

def run(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr

def bloques_server(texto):
    """Devuelve (fichero, cuerpo) de cada bloque 'server { ... }' del volcado de nginx -T."""
    out, fichero = [], None
    lineas = texto.splitlines()
    i = 0
    while i < len(lineas):
        l = lineas[i]
        m = re.match(r"# configuration file (.+):", l)
        if m:
            fichero = m.group(1)
        if re.match(r"\s*server\s*\{", re.sub(r"#.*", "", l)):
            prof, cuerpo = 0, []
            while i < len(lineas):
                s = re.sub(r"#.*", "", lineas[i])
                prof += s.count("{") - s.count("}")
                cuerpo.append(lineas[i])
                if prof <= 0 and "}" in s:
                    break
                i += 1
            out.append((fichero, "\n".join(cuerpo)))
        i += 1
    return out

fuentes = []
rc, txt = run(["nginx", "-T"])
if rc == 0:
    fuentes.append((None, txt))
rc, ps = run(["docker", "ps", "--format", "{{.Names}} {{.Image}}"])
if rc == 0:
    for linea in ps.splitlines():
        nombre, imagen = (linea.split() + [""])[:2]
        if "nginx" in imagen or "nginx" in nombre:
            rc2, t2 = run(["docker", "exec", nombre, "nginx", "-T"])
            if rc2 == 0:
                fuentes.append((nombre, t2))

candidatos = []
for contenedor, texto in fuentes:
    for fichero, cuerpo in bloques_server(texto):
        nombres = []
        for m in re.finditer(r"^\s*server_name\s+([^;]+);", cuerpo, re.M):
            nombres += m.group(1).split()
        if dominio not in nombres:
            continue
        roots = re.findall(r"^\s*root\s+([^;]+);", cuerpo, re.M)
        proxy = re.findall(r"^\s*proxy_pass\s+([^;]+);", cuerpo, re.M)
        cache = [l.strip() for l in cuerpo.splitlines()
                 if re.search(r"\b(expires|Cache-Control|immutable)\b", l) and not l.strip().startswith("#")]
        candidatos.append({"contenedor": contenedor, "fichero": fichero, "roots": roots,
                           "proxy": proxy, "ssl": "443" in cuerpo, "cache": cache})

# Preferir el bloque HTTPS con root
candidatos.sort(key=lambda c: (not c["roots"], not c["ssl"]))
res = {"encontrado": bool(candidatos and candidatos[0]["roots"]), "candidatos": candidatos}
if res["encontrado"]:
    c = candidatos[0]
    root = c["roots"][0].strip().strip("'\"")
    host = root
    if c["contenedor"]:
        rc, js = run(["docker", "inspect", c["contenedor"]])
        host = None
        if rc == 0:
            for mnt in json.loads(js)[0].get("Mounts", []):
                d = mnt.get("Destination", "").rstrip("/")
                if root == d or root.startswith(d + "/"):
                    host = mnt["Source"].rstrip("/") + root[len(d):]
                    break
    res.update({"root": root, "carpeta": host, "contenedor": c["contenedor"],
                "fichero": c["fichero"], "cache": c["cache"]})
print(json.dumps(res))
PY
)"

leer() { python3 -c "import json,sys; d=json.loads(sys.argv[1]); v=d.get(sys.argv[2]); print('' if v is None else (v if isinstance(v,str) else json.dumps(v, ensure_ascii=False)))" "$INFO" "$1"; }

if [ "$(leer encontrado)" != "true" ]; then
  error "No encuentro en $SERVIDOR un nginx que sirva $DOMINIO desde una carpeta."
  echo "Lo que he visto: $INFO"
  echo "Si la web está en otro servidor: PUBLICAR_SERVIDOR=usuario@host $0"
  exit 1
fi
CARPETA="$(leer carpeta)"
if [ -z "$CARPETA" ]; then
  error "nginx va en el contenedor $(leer contenedor) con root $(leer root), pero no sé a qué carpeta del servidor corresponde."
  exit 1
fi

echo
ok "nginx: $( [ -n "$(leer contenedor)" ] && echo "contenedor $(leer contenedor)" || echo "del sistema" ), config en $(leer fichero)"
ok "Carpeta de la web en el servidor: $CARPETA"
CACHE="$(leer cache)"
if echo "$CACHE" | grep -qiE "immutable|expires"; then
  echo "    Aviso de caché (no lo cambio): $CACHE"
  echo "    Si esto se aplica al HTML, quien ya visitó la web verá la versión vieja hasta que caduque."
fi
echo
echo "Se van a copiar: $FICHEROS"
echo "Antes se guarda la web actual en /var/backups/web-advisor-<fecha>.tgz"

if [ "$SOLO_COMPROBAR" = "1" ]; then
  ok "Modo comprobar: no se ha publicado nada."
  exit 0
fi

printf "¿Publicar ahora? [s/N] "
read -r RESP
case "$RESP" in s|S|si|SI|sí|Sí) ;; *) echo "Cancelado."; exit 0;; esac

# Subir a /tmp del servidor (el usuario SSH no escribe en la carpeta de la web)
(cd "$DIR" && COPYFILE_DISABLE=1 tar --exclude='.DS_Store' -czf - $FICHEROS) \
  | ssh "$SERVIDOR" "rm -rf /tmp/web_advisor && mkdir -p /tmp/web_advisor && tar -xzf - -C /tmp/web_advisor"
ok "Ficheros subidos a /tmp/web_advisor"

ssh "$SERVIDOR" "set -e
  CARPETA='$CARPETA'
  FECHA=\$(date +%Y%m%d-%H%M%S)
  sudo mkdir -p /var/backups
  sudo tar -czf /var/backups/web-advisor-\$FECHA.tgz -C \"\$CARPETA\" .
  echo \"Copia de seguridad: /var/backups/web-advisor-\$FECHA.tgz\"
  DUENO=\$(sudo stat -c '%u:%g' \"\$CARPETA\")
  sudo cp -R /tmp/web_advisor/. \"\$CARPETA\"/
  sudo chown -R \"\$DUENO\" \"\$CARPETA\"
  rm -rf /tmp/web_advisor
"

# Comprobar desde aquí, por la dirección pública: nginx escucha solo en la IP
# pública del servidor, así que una petición a 127.0.0.1 desde el propio
# servidor nunca llega. Cada página subida tiene que llegar igual que la local
# (el ?v= evita una caché intermedia).
FALLOS=""
PAGINAS="$(cd "$DIR" && find $FICHEROS -type f \( -name '*.html' -o -name '*.css' -o -name '*.txt' -o -name '*.xml' \))"
for f in $PAGINAS; do
  ruta="$f"
  case "$f" in index.html) ruta="" ;; */index.html) ruta="${f%index.html}" ;; esac
  curl -sf "https://$DOMINIO/$ruta?v=$(date +%s)" | cmp -s - "$DIR/$f" || FALLOS="$FALLOS $f"
done
if [ -z "$FALLOS" ]; then
  ok "Comprobado desde fuera: https://$DOMINIO sirve la web nueva."
else
  error "Estas páginas no llegan iguales que las locales:$FALLOS"
  echo "Puede ser una caché intermedia. Si siguen así, revisa $CARPETA en el servidor."
fi
ok "Web publicada. Si la ves antigua en tu navegador, es la caché: prueba en una ventana privada."
echo "Para volver atrás: descomprime la copia de /var/backups en $CARPETA"
