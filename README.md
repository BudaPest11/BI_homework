# BI_homework - Arany és részvényár elemzés

Üzleti intelligencia nagy házi feladat. A projekt azt vizsgálja, hogyan teljesített 1990 óta az amerikai részvénypiac az aranyhoz képest: mennyit ér aranyban mérve, menedék-e az arany válságok idején, és előre jelezhető-e a részvénypiac havi változása.

## Felépítés

- **Adatforrások:** saját Python REST API (napi részvényárak a Yahoo Finance-ről), havi aranyár CSV és amerikai inflációs CSV
- **ETL:** SSIS csomag, amely egy stage rétegen át tölti az adatokat az adattárházba, és összesíti őket
- **Adattárház:** SQL Server 2025 Express, csillagséma
- **Riport:** Power BI, 6 oldal
- **Elemzés:** Python notebook (Google Colab), korreláció és LSTM előrejelzés

## Mappák

- `GoldStock/api` – REST API
- `GoldStock/data` – CSV fájlok
- `GoldStock/sql` – adatbázis szkriptek
- `GoldStock/ssis` – SSIS projekt
- `GoldStock/powerbi` – Power BI riport
- `GoldStock/analysis` – Python notebook
- `GoldStock/docs` – dokumentáció

## Futtatás röviden

1. SSMS-ben futtasd le a `sql` mappa két szkriptjét.
2. Indítsd el az API-t: `pip install -r requirements.txt`, majd `python stock_api.py`.
3. Visual Studióban futtasd a `Package.dtsx` csomagot.
4. Nyisd meg a Power BI riportot, és nyomd meg a Frissítés gombot.
5. Töltsd fel a notebookot és a `UsaAndGoldPrice.csv` fájlt a Colabba, majd futtasd.
