# GPU Model Serving

Ansible готовит Ubuntu 24.04 и запускает три сервиса vLLM через Docker Compose на одной NVIDIA GPU. У каждого сервиса свой HTTP API. Модели отвечают за генерацию текста, векторизацию и ранжирование документов.

## Документация проекта

| Документ | Что в нём разобрано |
| --- | --- |
| [Архитектура](docs/architecture.md) | Где работают Ansible и vLLM, какие ресурсы разделяют контейнеры и как устроены три API |
| [Аудит инфраструктуры](docs/infrastructure-audit.md) | Ресурсы виртуальной машины, версии компонентов и критерии допуска к развёртыванию |
| [Инцидент 001](docs/incident-001-cpu-instructions.md) | Почему CUDA работала, а движок vLLM завершался при загрузке UCX |

[Разбор кейса в devops-cases](https://github.com/fiontech-ru/devops-cases/blob/main/mlops/README.md) объясняет, как сбой при ручном запуске повлиял на проверки Ansible.

## Развёртывание трёх моделей vLLM в гостевой ОС KVM

Ansible работает в Linux-контейнере Docker Desktop на Windows. Контейнер подключается по SSH напрямую к гостевой ОС KVM.

При первом запуске playbook устанавливает Python 3, если интерпретатора нет. Затем playbook проверяет готовность сервера к развёртыванию vLLM.

Playbook `provision.yml` устанавливает отсутствующие компоненты на сервере и проверяет вычисления CUDA в контейнере. Playbook `deploy.yml` развёртывает модели.

После настройки SSH выполнить подготовку сервера в разделе 5.4 и строгую проверку в разделе 5.5. Если сервер уже подготовлен и проверен, перейти к [разделу 6](#6-развернуть-модели).

| Среда | Действия |
| --- | --- |
| PowerShell на Windows | Собрать образ. Запустить контейнер. |
| Bash в контейнере | Проверить SSH-подключение. Запустить Ansible. Проверить результаты. |

## 1. Проверить условия запуска

| Компонент | Требование |
| --- | --- |
| Рабочая станция | Windows с Docker Desktop в режиме Linux containers |
| Гостевая ОС | Ubuntu 24.04, архитектура `x86_64` |
| SSH | Служба SSH запущена в гостевой ОС. SSH-порт доступен из контейнера |
| Закрытый ключ OpenSSH | По умолчанию `%USERPROFILE%\.ssh\id_ed25519` на Windows |
| Открытый ключ | Соответствующий ключ есть в `~/.ssh/authorized_keys` пользователя гостевой ОС |
| Подготовка сервера | Проброс NVIDIA GPU в гостевую ОС KVM. Права `sudo` или `root`. Службы под управлением systemd |
| Установка Python 3 | Доступ к репозиториям APT и права `sudo` или `root`, если Python 3 отсутствует |

Если гостевая ОС доступна только из сети гипервизора, настроить маршрут или проброс SSH-порта. Промежуточный SSH-сервер и `ProxyJump` в этой схеме не используются.

Устанавливать `python3`, `python3-apt` и `curl` вручную для этой проверки не требуется.

## 2. Настроить SSH

1. Открыть каталог проекта `gpu-model-serving`.
2. Если файл `.ssh/config` отсутствует, создать его из `.ssh/config.example`.
3. Открыть секцию `Host gpu-lab` в файле `.ssh/config`.

```sshconfig
Host gpu-lab
    HostName gpu.example.invalid
    User ansible
    Port 22
    IdentityFile /root/.ssh/id_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking ask
    UpdateHostKeys no
```

4. Заменить `gpu.example.invalid` на адрес гостевой ОС.
5. В поле `User` указать имя пользователя гостевой ОС.
6. В поле `Port` указать SSH-порт.

При пробросе порта использовать в полях `HostName` и `Port` адрес и порт, доступные из контейнера.

Путь `IdentityFile` указывает на копию закрытого ключа внутри контейнера. Если исходный ключ имеет другое имя, изменить только путь `source` на шаге 3.3.

Проверить содержимое `ansible/inventory.ini`.

```ini
[gpu_servers]
gpu-lab
```

Имя `gpu-lab` должно совпадать со значением `Host`. Адрес сервера указать только в `.ssh/config`.

В Git хранится только [пример конфигурации](.ssh/config.example). Правило `/.ssh/*` в [`.gitignore`](.gitignore) исключает локальный `.ssh/config`, а `!/.ssh/config.example` оставляет пример доступным для Git. Закрытый ключ хранится в профиле Windows.

Из корня проекта можно проверить, какое правило применяется и какие файлы уже отслеживает Git.

```powershell
git check-ignore -v -- .ssh/config
git ls-files -- .ssh/
```

Вторая команда должна вывести только `.ssh/config.example` после его добавления в Git. Если `.ssh/config` уже отслеживается, команда `git rm --cached -- .ssh/config` уберёт его из индекса и сохранит локальный файл. Предыдущие коммиты при этом не изменятся.

## 3. Запустить контейнер в PowerShell

### 3.1. Открыть PowerShell

Открыть PowerShell в корневом каталоге `gpu-model-serving`.

### 3.2. Собрать образ

Выполнить команду перед первым запуском. Повторить сборку после изменения `Dockerfile` или `docker-entrypoint.sh`.

```powershell
docker build -t gpu-model-serving-ansible:1.0 .
```

В контекст сборки входят только `Dockerfile` и `docker-entrypoint.sh`. Список файлов задаёт `.dockerignore`.

### 3.3. Запустить контейнер

Выполнить команду целиком. Не добавлять пробелы после знака переноса строки в PowerShell.

```powershell
docker run --rm -it `
    --name gpu-model-serving-ansible `
    --mount "type=bind,source=$($PWD.Path)\ansible,target=/workspace/ansible,readonly" `
    --mount "type=bind,source=$($PWD.Path)\.ssh\config,target=/run/ssh_config,readonly" `
    --mount "type=bind,source=$env:USERPROFILE\.ssh\id_ed25519,target=/run/ssh_key,readonly" `
    --volume "$($PWD.Path)\tests\results:/workspace/tests/results" `
    --volume "gpu-lab-hostkeys:/var/lib/gpu-ssh" `
    --tmpfs "/root/.ssh:rw,noexec,nosuid,nodev,mode=0700" `
    gpu-model-serving-ansible:1.0
```

Если ключ защищён парольной фразой, ввести её по запросу SSH-агента.

После запуска контейнера открывается Bash в каталоге `/workspace`.

Скрипт `docker-entrypoint.sh` создаёт каталог `/root/.ssh` с правами `0700`. Скрипт копирует закрытый ключ и SSH-конфиг с правами `0600`. Выполнять `install` и `ssh-add` вручную не требуется.

| Данные | Расположение и доступ |
| --- | --- |
| Исходный закрытый ключ | Профиль Windows. Контейнер получает доступ только для чтения указанного файла |
| Копия закрытого ключа | Временная файловая система `tmpfs`. Копия доступна до остановки контейнера |
| Доверенные ключи серверов | Файл `known_hosts` в томе Docker `gpu-lab-hostkeys`. Том сохраняется после удаления контейнера |
| Файлы Ansible | Каталог `/workspace/ansible` в контейнере. Доступ только для чтения |
| Отчёты | Каталог `tests\results` в проекте на Windows. Контейнер может записывать файлы |

## 4. Проверить настройки в Bash

Все команды следующих разделов выполнять внутри запущенного контейнера.

### 4.1. Проверить конфигурацию без подключения к серверу

```bash
ansible --version
pip show ansible-core cryptography
ansible-inventory --graph
ansible-playbook ansible/playbook.yml --syntax-check
ansible-playbook ansible/provision.yml --syntax-check
ansible-playbook ansible/deploy.yml --syntax-check
ansible-playbook ansible/verify.yml --syntax-check
ansible-playbook ansible/reliability.yml --syntax-check
ssh -G gpu-lab | grep -E '^(hostname|user|port|identityfile) '
```

Сравнить вывод команд с ожидаемыми значениями.

| Команда | Ожидаемый результат |
| --- | --- |
| `ansible --version` | Ansible Core 2.20.x использует `/workspace/ansible/ansible.cfg` |
| `pip show` | В выводе есть версии `ansible-core` и `cryptography` |
| `ansible-inventory --graph` | В группе `gpu_servers` есть узел `gpu-lab` |
| `ansible-playbook ... --syntax-check` | Проверка завершилась без ошибок |
| `ssh -G gpu-lab` | Адрес, пользователь, порт и путь к ключу совпадают с настройками из раздела 2 |

Команда `ssh` читает копию конфигурации из `/root/.ssh/config`. Для playbook параметр `ansible_ssh_common_args: "-F /run/ssh_config"` задаёт путь к исходному файлу.

### 4.2. Проверить SSH-подключение

Для этой проверки Python в гостевой ОС не требуется.

1. Выполнить команду подключения.

```bash
ssh gpu-lab 'hostname && whoami'
```

2. При первом подключении сверить отпечаток ключа сервера с данными из консоли KVM или от администратора.
3. При несовпадении отпечатков прервать подключение.
4. Если отпечатки совпадают, ввести `yes`.
5. Проверить имя узла и имя пользователя в выводе команды.

## 5. Запустить Ansible в Bash

Для отдельного аудита выбрать один из разделов 5.1–5.3. Для подготовки чистого сервера перейти к разделу 5.4.

### 5.1. Подготовить Python и сохранить отчёт

Если установка Python требует пароля `sudo`, перейти к команде с `-K`. В остальных случаях выполнить следующую команду.

```bash
ansible-playbook ansible/playbook.yml -e gpu_save_report=true
```

**Запуск с паролем `sudo`**

```bash
ansible-playbook ansible/playbook.yml -K -e gpu_save_report=true
```

При запросе `BECOME password` ввести пароль пользователя гостевой ОС.

В начале работы параметр `gather_facts: false` отключает автоматический сбор данных о сервере. Модуль `ansible.builtin.raw` проверяет наличие `/usr/bin/python3` через SSH.

Если Python отсутствует, playbook проверяет ОС и архитектуру. Затем он обновляет индекс APT и устанавливает `python3`. Если Python уже работает, playbook пропускает установку.

После подготовки Python модуль `ansible.builtin.setup` собирает данные о сервере. Дальнейшая проверка выполняется без повышения привилегий.

### 5.2. Подготовить только Python

Использовать этот режим для проверки доступа к виртуальной машине без GPU. Если `sudo` требует пароль, добавить `-K` к первой команде.

```bash
ansible-playbook ansible/playbook.yml --tags bootstrap
ansible gpu_servers -m ansible.builtin.ping
```

Модуль `ping` должен вернуть `"ping": "pong"`. При повторном запуске первой команды значение `changed` должно быть равно нулю.

### 5.3. Проверить сервер без установки пакетов

```bash
ansible-playbook ansible/playbook.yml --check
```

В режиме `--check` playbook не устанавливает пакеты и не записывает отчёт. Если Python отсутствует, проверка останавливается. Для установки Python выполнить действия из раздела 5.2.

### 5.4. Установить драйвер NVIDIA, Docker и NVIDIA Container Toolkit

Выполнять команды из `/workspace` в контейнере Ansible. Для чистой виртуальной машины начать с этого шага. Playbook `provision.yml` сам запускает `playbook.yml` для подготовки Python и проверки оборудования.

Перед запуском проверить доступ к репозиториям Ubuntu, `download.docker.com`, `nvidia.github.io` и Docker Hub. Обеспечить свободное место для образа vLLM и кеша моделей. При первом запуске Ansible загружает образ vLLM на сервер для проверки CUDA. Веса моделей загружаются на этапе развёртывания.

#### Выбрать разрешения

Открыть `ansible/vars/provisioning.yml`. Для разовых разрешений использовать `-e` при запуске. Значения в файле оставить без изменений.

| Параметр | По умолчанию | Действие при значении `true` |
| --- | --- | --- |
| `gpu_install_driver` | `true` | Установить рекомендованный Ubuntu драйвер, если драйвер отсутствует |
| `gpu_install_docker` | `true` | Установить Docker Engine и Compose при их отсутствии |
| `gpu_install_container_toolkit` | `true` | Установить недостающий NVIDIA Container Toolkit |
| `gpu_allow_reboot` | `false` | Разрешить перезагрузку гостевой ОС для завершения установки драйвера |
| `gpu_allow_docker_restart` | `false` | Разрешить перезапуск работающего Docker для регистрации NVIDIA Runtime |
| `gpu_grant_docker_access` | `false` | При отсутствии доступа добавить пользователя SSH в группу `docker` |

Если установка компонента запрещена, он должен быть доступен до запуска. Эти три параметра установки не отключают проверки готовности.

**Внимание.** Участник группы `docker` получает права уровня `root` на сервере. Перезагрузка гостевой ОС прерывает все её сервисы. Перезапуск Docker может остановить другие контейнеры. Проверить назначение виртуальной машины и права учётной записи.

#### Запустить подготовку

Для запуска с настройками по умолчанию выполнить следующую команду. Параметр `-K` запрашивает пароль `sudo`. При доступе без пароля убрать `-K`.

```bash
ansible-playbook ansible/provision.yml -K
```

При необходимости дополнительного разрешения playbook остановится с сообщением. Выполненные изменения сохранятся. Проверить причину остановки. Повторить команду с нужным параметром из таблицы.

Для выделенного сервера с разрешённым простоем и доверенной учётной записью можно заранее разрешить все три операции одним запуском.

```bash
ansible-playbook ansible/provision.yml -K \
  -e gpu_allow_reboot=true \
  -e gpu_allow_docker_restart=true \
  -e gpu_grant_docker_access=true
```

Не передавать `gpu_require_runtime=true` при подготовке чистой ОС. Этот параметр включает строгую проверку до установки пакетов. Для проверки без изменений использовать раздел 5.3.

#### Проверить результат подготовки

1. Роль `nvidia_driver` проверяет `nvidia-smi` и наличие компонентов драйвера. Если драйвера нет, роль запускает `ubuntu-drivers install --gpgpu`. Если после установки отсутствует `nvidia-smi`, роль подбирает пакет `nvidia-utils` для установленной ветки драйвера. При необходимости Ansible перезагружает гостевую ОС и ждёт восстановления SSH. Настройки гипервизора не меняются.
2. Роль `docker_engine` устанавливает Docker CE, Compose и Buildx на чистый сервер. Если Docker уже установлен, роль проверяет Compose. Конфликтующие пакеты автоматически не удаляются.
3. Роль `nvidia_container_toolkit` устанавливает Toolkit и проверяет регистрацию NVIDIA Runtime в Docker. Если регистрация нужна, роль вызывает `nvidia-ctk` для рабочей копии `daemon.json`. Перед заменой файла Ansible сверяет остальные параметры с исходными, проверяет конфигурацию через `dockerd --validate` и сохраняет резервную копию существующего файла. Роль запускает Docker и включает его автозапуск.
4. Ansible проверяет доступ к Docker от имени пользователя SSH. Временный контейнер с образом vLLM выполняет матричное умножение на GPU. Ansible проверяет результат и выводит версии vLLM и PyTorch и название GPU.

Проверить в `PLAY RECAP` значения `failed=0` и `unreachable=0`. Для проверки повторного применения ещё раз запустить `provision.yml` без разовых разрешений. При неизменном состоянии сервера ожидать `changed=0`. Ansible выполняет вычисление на GPU при каждом запуске.

Версии системных пакетов зависят от доступных на момент установки репозиториев. Для фиксации фактических версий выполнить следующий шаг после подготовки.

### 5.5. Проверить Docker и драйвер NVIDIA в строгом режиме

```bash
ansible-playbook ansible/playbook.yml -e gpu_require_runtime=true -e gpu_save_report=true
```

В обычном режиме playbook обнаруживает GPU по данным PCI или по ответу `nvidia-smi`. В строгом режиме все перечисленные ниже команды должны завершиться успешно.

- `nvidia-smi`
- `docker version`
- `docker compose version`
- `nvidia-ctk --version`
- `docker ps`

Playbook также проверяет занятость портов 8000–8002. Проверка не подтверждает выполнение вычислений CUDA.

## 6. Развернуть модели

После успешной строгой проверки запустить развёртывание. Выполнять команды в Bash запущенного контейнера Ansible из каталога `/workspace`.

### 6.1. Проверить условия развёртывания

1. Выбрать выделенную виртуальную машину с доступной NVIDIA GPU. Профиль рассчитан на одну RTX 3090 Ti с 24 ГБ видеопамяти.
2. Проверить доступ пользователя SSH к Docker Engine гостевой ОС в контексте `default`. Не передавать Docker socket в контейнер Ansible.
3. Проверить доступ гостевой ОС к Docker Hub и Hugging Face. Оставить место для образа, весов и временных файлов.
4. Проверить, что порты `8000`, `8001` и `8002` свободны или принадлежат этому развёртыванию.

Если на сервере остался стек от ручного запуска, проверить его владельца и занятые порты. Playbook не переносит старые контейнеры в новый проект. Не останавливать чужие сервисы для освобождения портов.

### 6.2. Проверить параметры моделей

Открыть `ansible/vars/serving.yml`. Проверить идентификатор GPU в `gpu_device`. По умолчанию все сервисы используют GPU `0`. Порты заданы в `ansible/vars/main.yml`.

| Сервис | Модель и ревизия | Адрес в гостевой ОС | Доля VRAM | Лимит токенов |
| --- | --- | --- | ---: | ---: |
| `generation` | [Qwen/Qwen2.5-0.5B-Instruct](https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct/commit/7ae557604adf67be50417f59c2c2f167def9a775) | `127.0.0.1:8000` | 0.25 | 1024 |
| `embedder` | [intfloat/multilingual-e5-small](https://huggingface.co/intfloat/multilingual-e5-small/commit/614241f622f53c4eeff9890bdc4f31cfecc418b3) | `127.0.0.1:8001` | 0.20 | 512 |
| `reranker` | [BAAI/bge-reranker-v2-m3](https://huggingface.co/BAAI/bge-reranker-v2-m3/commit/953dc6f6f85a1b2dbfca4c34a2796e7dde08d41e) | `127.0.0.1:8002` | 0.20 | 512 |

VRAM означает видеопамять. Параметр `--gpu-memory-utilization` задаёт бюджет для одного процесса vLLM. Фактический расход измерить на стенде.

[Шаблон Compose](ansible/templates/compose.yaml.j2) использует образ vLLM по digest, идентификатору содержимого образа. В [параметрах развёртывания](ansible/vars/serving.yml) также закреплены ревизии моделей и токенизаторов.

[Задача CUDA](ansible/tasks/cuda.yml) импортирует `vllm._C_stable_libtorch`. При смене образа сверить имя нативного модуля, поскольку оно зависит от сборки vLLM.

### 6.3. Запустить развёртывание

```bash
ansible-playbook ansible/deploy.yml
```

Если на сервере отсутствует `curl` и для установки нужен пароль `sudo`, добавить `-K`. Для остальных задач развёртывания повышение привилегий не требуется.

Playbook проверяет каталог проекта и порты. Затем он загружает образ при необходимости и выполняет матричное умножение на GPU через PyTorch. При ошибке CUDA запуск моделей прекращается.

Ansible проверяет конфигурацию командой `docker compose config --quiet` перед записью изменений. На сервере файл хранится в `~/gpu-model-serving/compose.yaml`. Проект Compose называется `gpu-model-serving`. Именованный том `hf-cache` хранит веса для всех трёх сервисов.

Сначала запускается `generation`, затем `embedder`, затем `reranker`. Перед запуском следующего сервиса Ansible ждёт ответа `/health`. Время ожидания одного сервиса задано в `gpu_start_timeout`. По умолчанию оно составляет 1200 секунд.

Дождаться завершения playbook. Проверить в `PLAY RECAP` значения `unreachable=0` и `failed=0`. При ошибке ранее запущенные сервисы могут продолжить работу. После устранения причины повторить команду.

## 7. Проверить API без остановки сервисов

```bash
ansible-playbook ansible/verify.yml
```

Ansible передаёт скрипт `ansible/files/test-models.sh` на сервер. Скрипт отправляет HTTP-запросы из гостевой ОС. Адрес `127.0.0.1` внутри управляющего контейнера относится к самому контейнеру.

Скрипт проверяет состояние контейнеров и HTTP 200 на `/health`. Затем он отправляет три запроса по очереди и повторяет их параллельно. Каждый сервис получает собственный запрос.

| Метод и путь | Условие успешной проверки |
| --- | --- |
| `POST /v1/chat/completions` | Ответ содержит непустой текст |
| `POST /v1/embeddings` | Вектор содержит 384 конечных числа. Хотя бы одно число отлично от нуля |
| `POST /v1/rerank` | В ответе есть все три индекса без повторов. Оценки конечны и упорядочены по убыванию. Нерелевантный документ занимает последнее место |

Первые два метода используют формат OpenAI. Для ранжирования используется отдельный маршрут vLLM.

При ошибке открыть раздел [Диагностика](#диагностика) и журнал соответствующего сервиса.

## 8. Проверить повторное развёртывание

Не менять параметры между запусками. Выполнить команды по очереди.

```bash
ansible-playbook ansible/deploy.yml -e gpu_expect_unchanged=true
ansible-playbook ansible/verify.yml
```

При первом запуске из этого блока Ansible повторно применяет конфигурацию. Он сравнивает ID контейнеров, время старта, счётчики перезапусков и состояние сервисов до и после применения.

Проверить `changed=0` в результате `deploy.yml`. Повторное выполнение `verify.yml` создаёт новый отчёт и увеличивает счётчик изменений. Оба запуска должны завершиться с `failed=0`.

## 9. Получить отчёты и завершить сеанс

После выполнения `verify.yml` Ansible копирует `report.log` и `compose.yaml` в отдельный каталог на управляющей машине. В Windows открыть `tests\results` в корне проекта. При потере SSH новый отчёт может отсутствовать.

```bash
ls -lt /workspace/tests/results/
grep -H 'OVERALL RESULT' /workspace/tests/results/gpu-lab-*/report.log
```

Сверить время запуска и имя каталога. На сервере в каталоге из строки `Evidence directory` остаются ответы JSON. При ошибке скрипт сохраняет там же `failure-compose.log`. Перед публикацией удалить из копий отчётов внутренние адреса, пути и конфиденциальные данные.

Завершить сеанс Bash.

```bash
exit
```

Сервисы в гостевой ОС продолжат работу. Для нового сеанса повторить шаг 3.3.

## Диагностика

| Признак | Действие |
| --- | --- |
| `bind source path does not exist` | Проверить в Windows пути к каталогу проекта, файлу `.ssh\config` и закрытому ключу. |
| Неверный адрес или пользователь | Выполнить `ssh -G gpu-lab`. Сравнить вывод с `.ssh/config`. |
| `Connection timed out` | Проверить адрес и порт. Проверить маршрут из контейнера до гостевой ОС. |
| `Host key verification failed` | Сверить отпечаток через доверенный канал. Не отключать проверку ключей. Не удалять запись до выяснения причины. |
| `Permission denied (publickey)` | Проверить поле `User`. Проверить наличие соответствующего открытого ключа в `authorized_keys` пользователя гостевой ОС. |
| `Missing sudo password` | Повторить запуск с `-K`. Проверить права пользователя на установку пакетов. |
| Ошибка APT | Проверить разрешение имён DNS и доступ к репозиториям из гостевой ОС. Проверить сообщения о блокировке APT. |
| Драйвер установлен, но `nvidia-smi` не работает | Выполнить `ssh gpu-lab 'nvidia-smi'`. Проверить версию ядра, модули NVIDIA, Secure Boot и ожидающую перезагрузку. Автоматическая переустановка отключена. |
| Установка драйвера требует перезагрузки | В окно обслуживания повторить `ansible-playbook ansible/provision.yml -K -e gpu_allow_reboot=true`. При запросе регистрации ключа MOK использовать консоль гостевой ОС KVM. |
| Docker требует перезапуска | Проверить запущенные контейнеры. При допустимом простое повторить подготовку с `-e gpu_allow_docker_restart=true`. |
| Нет доступа к Docker | Проверить права пользователя SSH. Для доверенного пользователя на выделенном стенде добавить `-e gpu_grant_docker_access=true` при повторном запуске. |
| Проверка CUDA не прошла | Проверить вывод задачи, доступ к образу по digest и совместимость драйвера с образом vLLM. Не переходить к развёртыванию моделей до успешного выполнения задачи CUDA. |
| GPU не обнаружена | Проверить проброс видеокарты в гостевую ОС. Для подготовки Python без GPU использовать раздел 5.2. |
| Не запускается сервис | Выполнить в контейнере `ssh gpu-lab 'cd ~/gpu-model-serving && docker compose -f compose.yaml ps -a'`. |
| Ошибка загрузки модели | Выполнить `ssh gpu-lab 'cd ~/gpu-model-serving && docker compose -f compose.yaml logs --tail 60 generation'`. Подставить имя проблемного сервиса. |
| Недостаточно видеопамяти | Выполнить `ssh gpu-lab nvidia-smi`. Проверить занятость GPU и параметры модели. |
| Нет отчёта об аудите | Проверить параметр `gpu_save_report=true`. Запустить playbook без `--check`. Проверить доступ на запись в `/workspace/tests/results`. |

## Документация

- [Ansible Core 2.20 и модуль raw](https://docs.ansible.com/projects/ansible-core/2.20/collections/ansible/builtin/raw_module.html)
- [Повышение привилегий Ansible](https://docs.ansible.com/projects/ansible-core/2.20/playbook_guide/playbooks_privilege_escalation.html)
- [OpenSSH и проверка ключей сервера](https://man.openbsd.org/ssh_config)
- [Docker ENTRYPOINT](https://docs.docker.com/reference/dockerfile/#entrypoint)
- [Подключение файлов в Docker](https://docs.docker.com/engine/storage/bind-mounts/)
- [Именованные тома Docker](https://docs.docker.com/engine/storage/volumes/)
- [Docker Compose и доступ к GPU](https://docs.docker.com/compose/how-tos/gpu-support/)
- [Параметры docker compose up](https://docs.docker.com/reference/cli/docker/compose/up/)
- [Запуск vLLM в Docker](https://docs.vllm.ai/en/latest/deployment/docker/)
- [Параметры vllm serve](https://docs.vllm.ai/en/latest/cli/serve/)
- [Установка драйверов NVIDIA на Ubuntu Server](https://documentation.ubuntu.com/server/how-to/graphics/install-nvidia-drivers/)
- [Установка Docker Engine на Ubuntu](https://docs.docker.com/engine/install/ubuntu/)
- [Права группы docker](https://docs.docker.com/engine/install/linux-postinstall/)
- [Установка NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)
