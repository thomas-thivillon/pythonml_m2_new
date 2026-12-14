#!/bin/bash
# =============================================================================
# Script d'initialisation SSP Cloud - session d'examen
# Rend l'écran JupyterLab reconnaissable depuis le fond de la salle :
#   1. thème sombre par défaut ;
#   2. bordure orange vif tout autour de la fenêtre.
# Garde une trace du déroulement du travail :
#   3. horodatage de chaque exécution de cellule, inscrit dans le notebook ;
#   4. tampon inscrit dans le notebook à chaque enregistrement (qui, où, quand) ;
#   5. journal d'activité (collages, exécutions, sorties de l'onglet...).
# Le script s'exécute au démarrage du service, avant le lancement de JupyterLab.
# =============================================================================

# Une étape qui échoue ne doit pas empêcher le service de démarrer.
set +e

# Dossiers de configuration (on respecte les variables de l'image si elles existent)
CONFIG_DIR="${JUPYTER_CONFIG_DIR:-$HOME/.jupyter}"
SETTINGS_DIR="${JUPYTERLAB_SETTINGS_DIR:-$CONFIG_DIR/lab/user-settings}"

# Dossier du journal d'activité (hors du dossier de travail affiché à l'étudiant)
JOURNAL_DIR="$HOME/.examen"

echo "[init-examen] Configuration dans : $CONFIG_DIR"

# -----------------------------------------------------------------------------
# 1. Thème sombre par défaut
# -----------------------------------------------------------------------------
THEME_DIR="$SETTINGS_DIR/@jupyterlab/apputils-extension"
mkdir -p "$THEME_DIR"
cat > "$THEME_DIR/themes.jupyterlab-settings" <<'EOF'
{
    "theme": "JupyterLab Dark"
}
EOF
echo "[init-examen] Thème sombre configuré."

# -----------------------------------------------------------------------------
# 2. Bordure orange (feuille de style personnalisée, JupyterLab >= 4.1)
#    Le cadre est dessiné par-dessus la page : il ne décale pas l'interface
#    et ne bloque pas les clics.
# -----------------------------------------------------------------------------
mkdir -p "$CONFIG_DIR/custom"
cat > "$CONFIG_DIR/custom/custom.css" <<'EOF'
body::after {
    content: "";
    position: fixed;
    inset: 0;
    border: 10px solid #ff7a00;
    pointer-events: none;
    z-index: 100000;
}
EOF

# Activation de la feuille de style. On l'ajoute dans les deux fichiers
# que JupyterLab peut lire, sans créer de doublon si le script tourne deux fois.
for CFG in "$CONFIG_DIR/jupyter_server_config.py" "$CONFIG_DIR/jupyter_lab_config.py"; do
    touch "$CFG"
    if ! grep -q "LabApp.custom_css" "$CFG"; then
        echo "c.LabApp.custom_css = True" >> "$CFG"
    fi
done
echo "[init-examen] Bordure orange configurée."

# -----------------------------------------------------------------------------
# 3. Horodatage des exécutions
#    JupyterLab inscrit dans les métadonnées de chaque cellule l'heure de sa
#    dernière exécution (champ "execution"). Visible dans le fichier .ipynb rendu.
# -----------------------------------------------------------------------------
NOTEBOOK_DIR="$SETTINGS_DIR/@jupyterlab/notebook-extension"
mkdir -p "$NOTEBOOK_DIR"
cat > "$NOTEBOOK_DIR/tracker.jupyterlab-settings" <<'EOF'
{
    "recordTiming": true
}
EOF
echo "[init-examen] Horodatage des exécutions configuré."

# -----------------------------------------------------------------------------
# 4. Tampon d'enregistrement
#    À chaque enregistrement d'un notebook dans ce service, le serveur Jupyter
#    ajoute une ligne dans les métadonnées du notebook (clé "examen_tracabilite") :
#    date, espace SSP Cloud (user-<identifiant>), nom du service, empreinte du
#    contenu, nombre de cellules modifiées depuis l'enregistrement précédent.
#    Si le fichier a été modifié puis enregistré sans tampon (hors d'un service
#    d'examen), l'empreinte ne correspond plus : "coherent" vaut false.
#    Une erreur dans ce code n'empêche jamais l'enregistrement.
# -----------------------------------------------------------------------------
cat > "$CONFIG_DIR/examen_tracabilite.py" <<'EOF'
"""Tampon inscrit dans les notebooks à chaque enregistrement (session d'examen)."""
import datetime
import hashlib
import json
import os
import socket

CLE = "examen_tracabilite"


def identite():
    """Espace SSP Cloud (user-<identifiant>) et nom du service."""
    espace = os.environ.get("KUBERNETES_NAMESPACE", "")
    if not espace:
        try:
            with open("/var/run/secrets/kubernetes.io/serviceaccount/namespace") as f:
                espace = f.read().strip()
        except Exception:
            espace = ""
    return {
        "espace": espace,
        "git": os.environ.get("GIT_USER_NAME", ""),
        "service": socket.gethostname(),
    }


def maintenant():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _source(cellule):
    src = cellule.get("source", "")
    return "".join(src) if isinstance(src, list) else str(src)


def _cellules(nb):
    """Liste (identifiant, type, source) des cellules d'un notebook."""
    sortie = []
    for i, cellule in enumerate(nb.get("cells", [])):
        sortie.append((str(cellule.get("id", i)), cellule.get("cell_type", ""), _source(cellule)))
    return sortie


def empreinte(nb):
    """Empreinte du contenu saisi (type et source des cellules, sans les sorties)."""
    contenu = [[t, s] for _, t, s in _cellules(nb)]
    return hashlib.sha256(json.dumps(contenu, ensure_ascii=False).encode("utf-8")).hexdigest()[:16]


def _journal(nb):
    bloc = nb.get("metadata", {}).get(CLE, {})
    lignes = bloc.get("enregistrements", []) if isinstance(bloc, dict) else []
    return list(lignes) if isinstance(lignes, list) else []


def tampon_avant_sauvegarde(model, path, contents_manager, **kwargs):
    try:
        if model.get("type") != "notebook" or not isinstance(model.get("content"), dict):
            return
        nb = model["content"]

        # Version actuellement sur le disque (avant cet enregistrement)
        ancien = None
        try:
            chemin = contents_manager._get_os_path(path)
            if os.path.isfile(chemin):
                with open(chemin, encoding="utf-8") as f:
                    ancien = json.load(f)
        except Exception:
            ancien = None

        recu = _journal(nb)
        if ancien is not None:
            # Le navigateur renvoie le journal tel qu'il était à l'ouverture :
            # on repart du journal du disque, qui est le plus complet.
            sur_disque = _journal(ancien)
            journal = sur_disque if len(sur_disque) >= len(recu) else recu
            reference = ancien
            origine = "suite" if journal else "premier_tampon"
        else:
            # Nouveau fichier dans ce service (création, copie ou dépôt)
            journal = recu
            reference = nb
            origine = "nouveau_fichier"

        # Le contenu de référence correspond-il à son dernier tampon ?
        coherent = None
        if journal:
            coherent = journal[-1].get("empreinte") == empreinte(reference)

        # Ampleur du changement depuis la version du disque
        avant = {i: s for i, _, s in _cellules(ancien)} if ancien is not None else {}
        apres = _cellules(nb)
        modifiees = sum(1 for i, _, s in apres if avant.get(i) != s)
        code = sum(len(s) for _, t, s in apres if t == "code")

        qui = identite()
        nouvelle = empreinte(nb)
        dernier = journal[-1] if journal else None
        if (
            dernier is not None
            and origine == "suite"
            and coherent
            and dernier.get("fichier") == path
            and dernier.get("empreinte") == nouvelle
            and dernier.get("espace") == qui["espace"]
            and dernier.get("service") == qui["service"]
        ):
            # Même contenu, même service : on met seulement la date à jour
            dernier["date_fin"] = maintenant()
        else:
            ligne = {"date": maintenant()}
            ligne.update(qui)
            ligne.update({
                "fichier": path,
                "origine": origine,
                "coherent": coherent,
                "empreinte": nouvelle,
                "cellules": len(apres),
                "cellules_modifiees": modifiees,
                "caracteres_code": code,
            })
            journal.append(ligne)

        nb.setdefault("metadata", {})[CLE] = {"enregistrements": journal}
    except Exception as erreur:  # ne jamais bloquer un enregistrement
        try:
            contents_manager.log.warning("[init-examen] tampon non inscrit : %s", erreur)
        except Exception:
            pass
EOF

for CFG in "$CONFIG_DIR/jupyter_server_config.py" "$CONFIG_DIR/jupyter_lab_config.py"; do
    touch "$CFG"
    if ! grep -q "examen_tracabilite" "$CFG"; then
        cat >> "$CFG" <<EOF

# Session d'examen : tampon inscrit dans les notebooks à chaque enregistrement
try:
    import sys
    if "$CONFIG_DIR" not in sys.path:
        sys.path.insert(0, "$CONFIG_DIR")
    from examen_tracabilite import tampon_avant_sauvegarde
    c.ContentsManager.pre_save_hook = tampon_avant_sauvegarde
except Exception as erreur:
    print("[init-examen] tampon d'enregistrement non activé :", erreur)
EOF
    fi
done
echo "[init-examen] Tampon d'enregistrement configuré."

# -----------------------------------------------------------------------------
# 5. Journal d'activité (extension jupyterlab-pioneer)
#    Une ligne par événement dans $JOURNAL_DIR/journal_activite.jsonl :
#    ouverture et enregistrement d'un notebook, exécution, ajout et suppression
#    de cellules, copier / couper / coller (avec le texte collé), sortie de
#    l'onglet JupyterLab et retour.
# -----------------------------------------------------------------------------
mkdir -p "$JOURNAL_DIR"
if pip install --quiet jupyterlab-pioneer; then
    cat > "$CONFIG_DIR/jupyter_jupyterlab_pioneer_config.py" <<EOF
import json
import sys

if "$CONFIG_DIR" not in sys.path:
    sys.path.insert(0, "$CONFIG_DIR")
from examen_tracabilite import identite, maintenant

JOURNAL = "$JOURNAL_DIR/journal_activite.jsonl"


def journal_examen(args):
    """Écrit un événement par ligne, avec la date du serveur et l'identité du service."""
    ligne = {"date": maintenant()}
    ligne.update(identite())
    donnees = args.get("data") or {}
    detail = donnees.get("eventDetail") or {}
    # L'événement d'ouverture contient les variables d'environnement du service
    # (dont les clés d'accès de l'étudiant) : on ne les écrit pas dans le journal.
    if isinstance(detail.get("eventInfo"), dict):
        detail["eventInfo"].pop("environ", None)
    ligne["evenement"] = detail
    ligne["notebook"] = donnees.get("notebookState")
    with open(JOURNAL, "a", encoding="utf-8") as f:
        f.write(json.dumps(ligne, ensure_ascii=False) + "\n")
    return {"exporter": "journal_examen"}


c.JupyterLabPioneerApp.exporters = [
    {"type": "custom_exporter", "args": {"id": "journal_examen"}},
]
c.JupyterLabPioneerApp.custom_exporter = {"journal_examen": journal_examen}
c.JupyterLabPioneerApp.activeEvents = [
    {"name": "NotebookOpenEvent", "logWholeNotebook": False},
    {"name": "NotebookSaveEvent", "logWholeNotebook": False},
    {"name": "NotebookHiddenEvent", "logWholeNotebook": False},
    {"name": "NotebookVisibleEvent", "logWholeNotebook": False},
    {"name": "CellExecuteEvent", "logWholeNotebook": False},
    {"name": "CellAddEvent", "logWholeNotebook": False},
    {"name": "CellRemoveEvent", "logWholeNotebook": False},
    {"name": "ClipboardCopyEvent", "logWholeNotebook": False},
    {"name": "ClipboardCutEvent", "logWholeNotebook": False},
    {"name": "ClipboardPasteEvent", "logWholeNotebook": False},
]
EOF
    echo "[init-examen] Journal d'activité configuré : $JOURNAL_DIR/journal_activite.jsonl"
else
    echo "[init-examen] ATTENTION : jupyterlab-pioneer n'a pas pu être installé, pas de journal d'activité."
fi

# -----------------------------------------------------------------------------
# Information utile pour le test : version de JupyterLab de l'image
# -----------------------------------------------------------------------------
if command -v jupyter >/dev/null 2>&1; then
    echo "[init-examen] Version de JupyterLab : $(jupyter lab --version 2>/dev/null)"
fi

echo "[init-examen] Terminé."
exit 0
