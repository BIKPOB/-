# Quiet VPN: спецификация валидируемой гибридной модели выбора

Дата: 2026-12-30
Статус: проект спецификации; не является утверждением о достигнутой эффективности.

## 1. Цель и критерии завершения

Одна общая логика принятия решений для Android и Windows, используемая и быстрым, и глубоким поиском. Платформенные различия допускаются только в механизмах измерения, тайм-аутах, системном VPN-движке и ограничениях ресурсов.

Модель должна оптимизировать не ICMP ping сам по себе, а ожидаемую полезность полного VPN-соединения:

- вероятность получить рабочий туннель;
- ожидаемое время до подтверждённого туннеля;
- goodput (полезная скорость через туннель);
- устойчивость и частоту обрывов;
- стоимость проверки (время, трафик, CPU/батарея).

Успехом считается только проверенное соединение через системный VPN. TCP connect, ICMP, TLS к endpoint или HTTPS через прокси — диагностические признаки, но не подтверждение VPN.

## 2. Предлагаемая архитектура

### 2.1 Контекст

Контекст (x) формируется из доступных на устройстве признаков: класс сети (Wi-Fi/mobile/Ethernet), локальный устойчивый scope, оператор и роуминг при доступности, диапазон Wi-Fi при достоверном определении, состояние сети/маршрута, измеренные RTT/потери, тип транспорта и доступность VPN-движка. Неизвестные значения остаются неизвестными, а не угадываются.

Wi-Fi scopes и mobile-carrier scopes разделены. В текущей реализации Quiet VPN межконтекстный prior отключён для всех вызовов с NetworkContext: контекстные наблюдения обучают только точную scope-модель. Межконтекстный prior допускается только после отдельного теста на negative transfer. Не использовать SSID/BSSID, открытые профили, credentials или сырые идентификаторы пользователя в журнале обучения.

### 2.2 Сигналы и стадии

Каждому сигналу присваивается семантический класс:

1. **Endpoint reachability:** ICMP/TCP/UDP hints, DNS, TLS. Используется для дешёвого предварительного отбора.
2. **Protocol/engine readiness:** запуск ядра, TUN/Wintun/WFP, native service, DNS/route readiness. Ошибки этой стадии относятся к локальному движку/устройству, не к удалённому серверу.
3. **Tunnel verification:** реальное поднятие туннеля и HTTPS/проверка доступности через VPN.
4. **Quality:** goodput, RTT через туннель, потери/повторные проверки, длительность стабильной сессии.

Нельзя объединять эти метрики в одну колонку ping или учить endpoint ICMP как VPN RTT.

### 2.3 Модель выбора

Исследовать и сравнить два прозрачных кандидата:

- **LinUCB** для контекстного выбора при ограниченном числе проверок;
- **Contextual Thompson Sampling** с корректной posterior-моделью для вероятности успеха/полезности.

Нейросеть не считается обязательной. Существующую малую сеть 4096→8→1 оставить только как baseline-кандидат; сравнить с линейными/байесовскими моделями на одинаковых replay и field-trial данных. Не назначать фиксированные веса 65/25/10 без подгонки и проверки на отложенных данных.

Рекомендуемая декомпозиция вместо одного непрозрачного score:

- (p_s(x,a)): вероятность успешного туннеля;
- (T(x,a)): прогноз времени до подтверждения;
- (G(x,a)): прогноз goodput при успешном соединении;
- (R(x,a)): риск нестабильности/обрыва;
- (C(x,a)): стоимость проверки.

Ранжирование по ожидаемой полезности с явными продуктово заданными ограничениями:
(U = p_s [w_g \cdot \hat G + w_r \cdot (1-\hat R)] - w_t \cdot \hat T - w_c \cdot \hat C).
Все величины нормализуются по заранее определённым шкалам; коэффициенты выбираются по пользовательским приоритетам и калибруются на validation set, а не вручную под отдельный пример. Для отсутствующих/неуверенных прогнозов применять консервативные priors и exploration, не выдумывать измерения.

Добавить детектор смены режима (CUSUM или проверенный аналог) только после offline-проверки ложных срабатываний. Старые данные должны затухать, но единичный timeout не должен навсегда блокировать сервер.

### 2.4 Обучение и причинность исходов

Обучающие метки разделить по причине:

- positive: туннель реально поднят и подтверждён;
- server-attributed negative: удалённый endpoint/протокол достоверно отказал при исправном локальном движке и неизменном маршруте;
- censored/unknown: timeout, отмена, смена сети, системный DNS/интернет outage, неизвестная причина;
- local failure: Xray/Wintun/AWG/TUN/WFP/permission/engine startup — не штрафовать сервер.

Unknown/censored outcomes не считать обычными отрицательными метками. Один групповой локальный отказ должен блокировать обучение отрицательным исходом всех кандидатов этой группы.

### 2.5 Быстрый поиск

- Жёсткий общий deadline; время распределяется между дешёвым screening и реальными tunnel attempts.
- Исторически успешные профили получают приоритет только в точном/достаточно близком контексте и при отсутствии свежего подтверждённого отказа.
- Обязательное разнообразие протоколов и источников, но без фиксированного штрафа WireGuard/AmneziaWG.
- Не ждать окончания всех endpoint probes, если уже есть достаточно сильный кандидат; first-win может завершить скрининг, но не пропустить подтверждение полного VPN.
- Сохранить резерв времени на минимум несколько полноценных tunnel attempts. Бюджет должен измеряться по Stopwatch/deadline, а не по количеству профилей, показанному как секунды.

### 2.6 Глубокий поиск

- Большой пул, пакетные измерения, отдельные endpoint dedup и protocol-specific checks.
- Параллельное исследование с ограничением CPU/сокетов/процессов; не выполнять неограниченный ICMP subprocess на каждый профиль.
- Повторные проверки качества только для прошедших tunnel verification.
- Раунды расширяют пул по uncertainty/diversity, а не повторяют одни и те же первые 32 записи.
- Сетевой handover или локальная ошибка движка приостанавливает/перезапускает раунд без отрицательного обучения.

## 3. Быстрый анализ списка серверов

Развести состояния UI: «не проверен», «endpoint отвечает», «туннель подтверждён», «не отвечает», «ошибка локальной проверки», «устаревший результат».

Оптимизации, подлежащие измерению:

- deduplicate endpoint probes по нормализованному host:port и share in-flight Future;
- ограниченный worker pool, отдельные лимиты TCP и ICMP;
- короткий TCP connect timeout с измерением фактического elapsed time;
- DNS resolution cache с TTL и привязкой к network generation; отмена старых lookup при handover;
- TTL-кэш health результатов, stale-while-revalidate для отрисовки списка;
- lazy rows и мемоизация фильтрации/сортировки;
- не перестраивать/пересортировывать весь список на каждом обновлении неранжирующего health статуса;
- измерять время до первого результата, время полного sweep, P50/P95, количество уникальных endpoint probes, CPU и UI frame jank.

ICMP — только hint. Для UDP endpoint отсутствие ICMP не означает, что WireGuard/AWG не работает.

## 4. Экспериментальная валидация

### Offline replay

Сохранить хронологию независимых событий и сетевой контекст. Использовать temporal split (train раньше validation/test позже), группировать по сетевому scope и времени, не допускать leakage от будущих измерений. Сравнить:

1. текущий AdaptiveSelector;
2. простую baseline (история + endpoint hints);
3. LinUCB;
4. Contextual Thompson Sampling;
5. текущую нейросеть;
6. гибрид с change detection (только если он обоснован).

Метрики: success@1, success@k, время до первого подтверждённого туннеля, число tunnel attempts, Brier score/log loss и calibration error для (p_s), goodput, стабильность, overhead. Offline replay не может узнать контрфактический результат непроверенных серверов — не выдавать его за полевое доказательство.

### Paired field trials

После replay — ограниченные парные испытания в одном устройстве, одном сетевом scope и близком временном окне, с безопасной рандомизацией порядка. Не прерывать действующий рабочий туннель ради эксперимента. Отдельно Android/Windows и Wi-Fi/mobile. Сравнивать медиану и P90/P95, доверительные интервалы и размер эффекта.

### Release gates

Релиз не готов, пока не выполнено всё:

- общая модель реально подключена к fast и deep search на Android и Windows;
- модель получает только корректно атрибутированные исходы;
- список серверов проходит нагрузочный benchmark на больших списках;
- Android CI и Windows CI зелёные на точном release SHA;
- физические проверки Android Wi-Fi/mobile и Windows Ethernet/Wi-Fi завершены;
- нет регрессии по tunnel success, а время поиска/проверки списка улучшено по заранее заданным критериям;
- документы, логи и UI не называют endpoint ICMP «VPN ping»;
- нет сброса существующих пользовательских профилей/учётных данных без отдельного решения.

## 5. Известные ограничения

Это спецификация разработки, а не доказательство, что LinUCB/Thompson Sampling автоматически лучше нейросети. Выбор победителя определяется экспериментами. Модель не должна обещать оптимальный сервер, когда данные не позволяют отличить кандидатов; в таком случае нужна безопасная исследовательская попытка и явная неопределённость.


## 6. Research update — 2026-12-30

Two primary research results refine the candidate comparison:

- Agrawal & Goyal, *Thompson Sampling for Contextual Bandits with Linear Payoffs*, ICML/PMLR 2013: gives high-probability regret guarantees for a stochastic contextual linear-payoff setting. This supports Contextual Thompson Sampling as a serious baseline, but the assumptions do not establish robustness to abrupt VPN/network regime changes or censored tunnel outcomes. https://proceedings.mlr.press/v28/agrawal13.html
- Liu, Van Roy & Xu, *Nonstationary Bandit Learning via Predictive Sampling*, AISTATS/PMLR 2023: shows that ordinary Thompson Sampling can perform poorly in nonstationary environments when information loses value at different rates; predictive sampling explicitly accounts for information staleness. Quiet VPN has this nonstationarity (network handovers, changing carrier paths, endpoint churn and censorship), so plain TS must not be presumed the winner. https://proceedings.mlr.press/v206/liu23e.html

### Consequence for Quiet VPN

The evaluation matrix must include at least: current neural selector, simple context-scoped recency baseline, LinUCB, contextual Thompson Sampling, and a discounted/sliding-window or change-aware variant. Keep separate Wi-Fi/mobile scopes and compare performance after controlled regime changes. Measure both selection quality and probability calibration (Brier score/log loss); do not choose a model from cumulative success rate alone. The 2023 result motivates testing recency/change adaptation, not copying predictive sampling without checking its computational cost and fit to our small on-device data.
