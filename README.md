# Microsoft Store – les mises à jour « fantômes » qui reviennent chaque jour

🇫🇷 Français · [🇬🇧 English below](#english)

Sur certains PC Windows 11, le Microsoft Store propose **tous les jours la même mise à jour** pour quelques applis.
Chez nous, c'était Pense-bêtes (Sticky Notes), Xbox TCUI et Xbox Identity Provider.
Tu cliques sur « Mettre à jour », le téléchargement se fait, tout semble réussi… et le lendemain, la mise à jour est de retour.
Ce dépôt explique d'où vient la boucle et propose des scripts pour la détecter et la corriger.

> ⚠️ Ce correctif n'est pas officiel. Il n'est ni fait ni approuvé par Microsoft. Tu l'utilises à tes propres risques.
> `fix.ps1` **supprime puis réinstalle** les applis concernées pour **tous les comptes** du PC : lis la [section 4](#4-à-savoir) avant.

---

## 1. Le problème

### Ce qui se passe
- Chaque jour, le Store affiche « Mise à jour disponible » pour les mêmes applis.
- Les mettre à jour ne change rien : elles reviennent dans la liste le lendemain.
- Si tu cliques toi-même sur « Obtenir les mises à jour », le Store **ne trouve rien**. C'est la vérification automatique de Windows,
  faite en arrière-plan, qui les remet dans la liste.
- Effet de bord : l'appli peut **rester sur une ancienne version sans que tu le saches**. Chez nous, le Store avait téléchargé
  Pense-bêtes 6.1.4.0, mais le compte utilisait toujours la version 4.0.6104.

### La cause
Windows cherche les mises à jour du Store de deux façons :

| | Recherche « appareil » | Recherche « utilisateur » |
|---|---|---|
| Lancée par | Windows Update (orchestrateur USO), chaque jour, en tant que SYSTEM | Le Store quand tu cliques « Obtenir les mises à jour », ou Windows Update pour ta session |
| Regarde | les applis de **tous les comptes** inscrits sur le PC | les applis de **ton** compte seulement |
| Résultat chez nous | **3** mises à jour | **0** |

Le problème, c'est que l'installation, elle, ne travaille que pour le compte courant.

Sur notre PC, le compte en trop s'appelait **WsiAccount**. C'est un compte local géré par Windows et utilisé pour la
[connexion web (Web sign-in)](https://learn.microsoft.com/windows/security/identity-protection/web-sign-in).
Il est caché, et désactivé tant que la connexion web ne sert pas. Sur un PC qui ne l'utilise pas, il n'ouvre jamais de session.
Windows y avait pourtant inscrit les applis du Store au moment de la première installation. Or les applis d'un compte ne sont
mises à jour qu'à l'ouverture de session de ce compte : ses inscriptions sont donc restées figées.

Pour les trois applis qui bouclaient, l'inscription de WsiAccount n'avait pas le **paquet de langue français**
(`split.language-fr`), alors que notre compte l'avait. Les autres applis inscrites pour WsiAccount, sans paquet de langue, ne bouclaient pas.
D'après nos constats, la boucle tourne ainsi :

1. La recherche « appareil » voit qu'il manque quelque chose à WsiAccount et propose la mise à jour.
2. Le Store retélécharge la **même version** et la prépare pour le système (`S-1-5-18`).
3. Il ne change rien à ton compte, qui est déjà complet. Le journal du Store le dit lui-même : *« package status did not update »*.
4. WsiAccount ne se connecte jamais : rien ne change pour lui, et tout recommence le lendemain.

Dans le journal de Windows Update, on retrouvait les **mêmes identifiants de mise à jour** chaque jour.

### Pourquoi les solutions évidentes ne marchent pas
- **Supprimer le profil de WsiAccount** (`C:\Users\WsiAccount`) ne change rien : les inscriptions d'applis sont liées
  à l'identifiant (SID) du compte, pas à son dossier.
- **`Remove-AppxPackage -User <SID>`** pour ce compte reste bloqué en `Installed(pending removal)`.
  La suppression ne sera faite qu'à sa prochaine ouverture de session, qui n'arrive jamais.
  Et la recherche « appareil » compte toujours le paquet.
- **Réparer ou réinitialiser l'appli**, vider le cache du Store ou `SoftwareDistribution` ne touche pas aux inscriptions des autres comptes.
- On n'a pas supprimé le compte WsiAccount lui-même : il est géré par Windows.

### Quel est l'impact ?
| Question | Réponse |
|---|---|
| Faille de sécurité ? | **Non.** C'est une boucle sans fin, pas une faille |
| Ce que ça coûte | Un téléchargement inutile par appli et par jour, une liste de mises à jour qui ne se vide jamais, et parfois une appli **restée sur une ancienne version** |
| Qui est concerné ? | Les PC où un compte qui ne se connecte jamais (compte système comme WsiAccount, ancien compte supprimé…) garde des inscriptions d'applis |
| Correctif officiel ? | **Aucun** connu à ce jour. D'autres utilisateurs décrivent le même symptôme, sans explication ([exemple](https://learn.microsoft.com/en-us/answers/questions/4290690/microsoft-store-keeps-trying-to-update-apps-repeat)) |

### Comment le vérifier sur ton PC
Le plus simple est de lancer `check.ps1` (voir la section 3). Sinon, à la main :
```powershell
# Journal du Store : la recherche « appareil » trouve-t-elle plus que la recherche « utilisateur » ?
Get-WinEvent -LogName Microsoft-Windows-Store/Operational -MaxEvents 3000 |
  Where-Object { $_.Message -match 'EndScanForUpdates' } |
  ForEach-Object { if ($_.Message -match 'ClientAppId = \S*?(DeviceScan|UserScan)\S*\s+NumberOfApplicableUpdates = (\d+)') {
    '{0:yyyy-MM-dd HH:mm}  {1,-10} {2}' -f $_.TimeCreated, $Matches[1], $Matches[2] } }

# En administrateur : quels comptes ont encore l'appli inscrite, et dans quel état ?
Get-AppxPackage -AllUsers -Name Microsoft.MicrosoftStickyNotes | Select-Object -ExpandProperty PackageUserInformation
```
Si `DeviceScan` trouve chaque jour plus que `UserScan`, et qu'un autre compte que le tien apparaît en `Installed`, tu es
probablement concerné. Attention, ces chiffres du journal comptent aussi les mises à jour de *frameworks*
(bibliothèques comme Windows App Runtime) : un écart est un indice, pas une preuve. `check.ps1` compare, lui, la liste exacte des applis.

---

## 2. La solution

Il faut qu'**aucun compte fantôme ne garde d'inscription** de l'appli, puis la réinstaller pour toi :

1. `Remove-AppxPackage -Package <bundle> -AllUsers` retire l'appli de **tous** les comptes d'un coup, y compris ceux qui ne
   se connectent jamais. Sur notre Windows 11 (build 26300), cette commande retire aussi l'appli de l'image Windows
   (déprovisionnement) et efface ses fichiers.
2. Réinstaller l'appli depuis le Store.
3. Si le Store se contente de la préparer pour le système sans l'inscrire pour toi, l'inscrire avec
   `Add-AppxPackage -RegisterByFamilyName -MainPackage <famille>`.

Résultat chez nous : la recherche « appareil » est passée de **3 à 0** mise à jour, et Pense-bêtes est enfin vraiment en 6.1.4.0.

### Ce que fait `check.ps1` (lecture seule)
1. Il lit le journal du Store et compare, jour par jour, ce que trouvent la recherche « appareil » et la recherche « utilisateur ».
   C'est un indice seulement, car ces chiffres comptent aussi les frameworks.
2. Il relance les deux recherches tout de suite, **sans rien installer**, et compare la liste des applis trouvées.
   La recherche « appareil » tourne en tant que SYSTEM, comme celle de Windows Update, grâce à une tâche planifiée temporaire.
   La tâche et son dossier, réservé à SYSTEM et aux administrateurs, sont supprimés juste après.
   Compte 1 à 3 minutes.
3. Pour chaque appli trouvée seulement par la recherche « appareil », il indique quel autre compte la garde inscrite,
   son état, et les paquets de langue ou d'échelle qu'il lui manque.
4. Il liste tous les autres comptes qui ont encore des applis du Store inscrites. Ce sont les boucles possibles à l'avenir.

Code de sortie : `0` = rien à signaler, `1` = mises à jour fantômes trouvées, `2` = erreur.

### Ce que fait `fix.ps1`
1. Il trouve les applis concernées comme `check.ps1`, ou prend celles que tu lui donnes avec `-Name`.
2. Il affiche le plan : comptes concernés, paquets à retirer, données à sauvegarder. Avec `-DryRun`, il s'arrête là.
3. Il demande confirmation (`YES` ou `OUI`).
4. Pour chaque appli :
   1. il ferme l'appli ;
   2. il **copie tes données de l'appli** (`%LOCALAPPDATA%\Packages\<famille>`) dans `backup\<date>\` ;
   3. il la retire pour tous les comptes ;
   4. il ouvre sa page dans le Store : **tu cliques sur Obtenir / Installer** ;
   5. il attend le paquet et l'inscrit pour ton compte si le Store ne l'a fait que pour le système.
5. Il relance la recherche « appareil » pour confirmer qu'il ne reste rien.

Ce dépôt ne contient aucun fichier binaire : les applis sont réinstallées depuis le Microsoft Store.

---

## 3. Utilisation

### Prérequis
- Windows 11 (testé sur la build 26300), avec **Windows PowerShell 5.1** (`powershell.exe`, pas `pwsh`).
- Un PowerShell **lancé en administrateur depuis ta propre session**. Si tu passes par un autre compte administrateur
  au moment de l'UAC, l'appli serait réinstallée pour ce compte-là, pas pour toi.
  Les scripts te préviennent si c'est le cas.

### Diagnostic (ne modifie rien)
```powershell
powershell -ExecutionPolicy Bypass -File .\check.ps1
```
Exemple de résultat après correction (extrait) :
```
== Store update search now ==
[*]  Searching Store updates for your account...
[*]  Searching Store updates for the whole device (as SYSTEM, can take a minute)...
[*]  Your account: 0 update(s)   Device (all accounts): 0 update(s)
[OK] No phantom update: the device scan finds nothing that your own scan does not.

== Other accounts with Store apps registered ==
[*]  MON-PC\WsiAccount (S-1-5-21-...-1002, disabled): 4 Store app(s) registered, 1 lacking a pack that you have
       RealtekSemiconductorCorp.RealtekAudioControl_dt26b99r8h8gj

No phantom update.
```
La dernière ligne de la section « Other accounts » est une appli à surveiller. Elle ne boucle pas aujourd'hui, mais elle pourrait
se mettre à boucler à sa prochaine mise à jour (voir la section 4).
Avant la correction, les mêmes recherches, faites à la main, donnaient **3** mises à jour pour l'appareil contre **0** pour
notre compte. Pour Pense-bêtes, Xbox TCUI et Xbox Identity Provider, WsiAccount (désactivé) était en `Installed`
sans `split.language-fr`. Dans ce cas, `check.ps1` les signale en `[X]`, avec le compte et le paquet manquant.

### Simulation (ne modifie rien)
```powershell
powershell -ExecutionPolicy Bypass -File .\fix.ps1 -DryRun
```

### Correction
```powershell
powershell -ExecutionPolicy Bypass -File .\fix.ps1
```
Pour traiter une appli précise, même si elle ne boucle pas aujourd'hui :
```powershell
powershell -ExecutionPolicy Bypass -File .\fix.ps1 -Name Microsoft.MicrosoftStickyNotes
```

### Vérification
Relance `check.ps1` : il doit afficher `No phantom update`. Ferme et rouvre le Store s'il montre encore une ancienne entrée « Mettre à jour ».

---

## 4. À savoir

- **La suppression efface les données locales de l'appli**, pour tous les comptes. Par exemple, les notes de Pense-bêtes qui
  ne sont pas synchronisées avec un compte Microsoft. `fix.ps1` copie d'abord **les tiennes** dans `backup\`.
  Pour les remettre : ferme l'appli, puis recopie le dossier `LocalState` sauvegardé dans `%LOCALAPPDATA%\Packages\<famille>\`.
- **Si l'autre compte est une vraie personne** qui ne s'est pas connectée depuis longtemps, il y a plus simple :
  qu'elle ouvre sa session une fois. Windows met alors ses applis à jour, et la boucle s'arrête. Sinon, `fix.ps1` retire
  aussi l'appli pour elle, et elle devra la réinstaller.
- **L'appli disparaît de l'image Windows** (sur notre build) : un compte créé plus tard ne l'aura pas d'office. Il pourra
  l'installer depuis le Store.
- **Ça peut revenir avec une autre appli.** Si une appli encore inscrite pour le compte fantôme reçoit un jour un paquet de
  langue, elle peut se mettre à boucler à son tour. `check.ps1` liste ces applis : relance-le si une nouvelle mise à jour revient chaque jour.
- **Le Store garde parfois l'ancienne entrée** « Mettre à jour » jusqu'à ce qu'on le ferme et le rouvre.
- **Ce n'est pas le même problème** quand une mise à jour échoue avec une erreur, par exemple `0x80073D02` : l'appli était
  ouverte pendant la mise à jour. Ferme-la et relance la mise à jour.
- La recherche utilise l'API `AppInstallManager.SearchForAllUpdatesAsync`, avec l'installation automatique désactivée.
  La recherche classique de l'agent Windows Update (`Microsoft.Update.Session`) ne voit pas ces mises à jour, et
  `UsoClient StartScan` ne relance pas la recherche des applis.
- **Testé sur** : Windows 11 Pro 26H2 (build 26300), en français, Microsoft Store 22610.1401.18.0. Trois applis corrigées :
  Pense-bêtes, Xbox TCUI et Xbox Identity Provider. Après correction, la recherche « appareil » ne trouvait plus rien.
- Le correctif idéal serait que Windows ignore, dans la recherche « appareil », les comptes qui ne se connectent jamais,
  ou qu'il mette à jour leurs inscriptions.

## Références
- [Microsoft – Web sign-in pour Windows (compte WsiAccount)](https://learn.microsoft.com/windows/security/identity-protection/web-sign-in)
- [Microsoft Q&A – « What is WSIaccount, WIN 11 »](https://learn.microsoft.com/en-us/answers/questions/3916428/what-is-wsiaccount-win-11)
- [Microsoft Q&A – « Microsoft Store keeps trying to update apps repeatedly »](https://learn.microsoft.com/en-us/answers/questions/4290690/microsoft-store-keeps-trying-to-update-apps-repeat)
- [AppInstallManager (Windows.ApplicationModel.Store.Preview.InstallControl)](https://learn.microsoft.com/uwp/api/windows.applicationmodel.store.preview.installcontrol.appinstallmanager)
- [Get-AppxPackage](https://learn.microsoft.com/powershell/module/appx/get-appxpackage) ·
  [Remove-AppxPackage](https://learn.microsoft.com/powershell/module/appx/remove-appxpackage) ·
  [Add-AppxPackage](https://learn.microsoft.com/powershell/module/appx/add-appxpackage)

---

<a id="english"></a>
## 🇬🇧 English

**Problem.** On some Windows 11 PCs, the Microsoft Store offers the **same app updates every day**. On ours, these were
Sticky Notes, Xbox TCUI and Xbox Identity Provider. Updating them "succeeds", and they are back the next day.
A manual "Get updates" in the Store finds nothing.

**Cause.** The Windows Update orchestrator runs a daily Store **device scan** as SYSTEM
(`MoUpdateOrchestratorDeviceScan`). It evaluates the apps of **every account** registered on the PC.
The user scan only looks at your account, and the install only touches the current user.
On our PC, the hidden, disabled, system-managed **WsiAccount** (used by Web sign-in) still held "Installed" registrations
from the Windows image. For the three looping apps, these registrations lacked the `split.language-fr` resource pack that the
signed-in user has. The device scan therefore offered the update every day: 3 updates, against 0 for the user scan.
The Store re-downloaded the same version and staged it for `S-1-5-18`. Nothing changed for the user, who was already complete
(Store log: "package status did not update"). WsiAccount never signs in, so it never got the update either, and the loop repeated.
A side effect: Sticky Notes 6.1.4.0 had been downloaded, but the user was in fact still running 4.0.6104.

Other fixes do not work:
- Deleting the WsiAccount profile does nothing, because AppX state is per SID.
- `Remove-AppxPackage -User <SID>` for an account that never signs in stays `Installed(pending removal)` forever, and the scan still counts it.

**Fix.**
1. `Remove-AppxPackage -Package <bundle> -AllUsers`. On build 26300 it also deprovisions the app and deletes its files.
2. Reinstall from the Store.
3. If the Store only staged it, `Add-AppxPackage -RegisterByFamilyName -MainPackage <family>`.

Device scan after the fix: 0.

**Usage** (elevated **Windows PowerShell 5.1**, opened by the signed-in user, not with another admin account):

```powershell
powershell -ExecutionPolicy Bypass -File .\check.ps1          # read-only: log history, device vs user scan, stale registrations
powershell -ExecutionPolicy Bypass -File .\fix.ps1 -DryRun    # show the plan only
powershell -ExecutionPolicy Bypass -File .\fix.ps1            # back up your app data, remove for all users, reinstall, register
```

`check.ps1` runs the same search as the orchestrator, `AppInstallManager.SearchForAllUpdatesAsync` with auto-install off.
It runs once as you and once as SYSTEM, through a temporary scheduled task whose folder only SYSTEM and Administrators can access.
It reports the apps that only the device scan finds, which account holds them, and which packs that account lacks.
Exit codes: 0 = clean, 1 = phantom updates, 2 = error.

`fix.ps1` closes each app and backs up `%LOCALAPPDATA%\Packages\<family>` to `backup\`. It then removes the app for all users,
opens its Store page (you click Get/Install), registers it for you if needed, and re-runs the device scan.

Caveats:
- Removal deletes the app's local data for **every** account.
- On build 26300 the app is also removed from the image.
- If the other account is a real person, signing in once with it is enough to update its apps.
- Another app can start looping later if one of the stale registrations gains a language pack: re-run `check.ps1`.

This fix is unofficial and you use it at your own risk.

## License
Scripts: MIT (see `LICENSE`).
