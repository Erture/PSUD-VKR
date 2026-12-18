"""Экранный слой приложения. Операции записи делегируются Database."""
import json
import logging
from pathlib import Path
from PySide6.QtCore import Qt, QAbstractTableModel, QModelIndex, QSortFilterProxyModel, QObject, Signal, Slot, QRunnable, QThreadPool
from PySide6.QtWidgets import (QMainWindow, QWidget, QVBoxLayout, QHBoxLayout, QLabel,
    QPushButton, QComboBox, QTabWidget, QTableView, QLineEdit, QMessageBox, QFileDialog,
    QDialog, QFormLayout, QCheckBox, QPlainTextEdit, QDialogButtonBox, QSplitter,
    QHeaderView, QAbstractItemView, QApplication)
import psycopg
from .db import Database
from .files import load_dataset, write_csv, write_json
from .config import ROOT, ROLES

LOG = logging.getLogger(__name__)
LABELS = dict(dataset_id='Датасет', source='Источник', version='Версия датасета', received_at='Получен',
    loaded_at='Загружен', record_count='Записей', record_id='ID записи', row_number='Строка',
    osm_type='Тип OSM', osm_id='OSM ID', name='Название', leisure='Категория', geometry_type='Геометрия',
    rule_id='ID правила', code='Код правила', active='Активно', version_no='Версия', check_type='Тип проверки',
    parameters='Параметры', applicability='Применимость', mandatory='Обязательное', severity='Критичность',
    used='Использовалось', run_id='Запуск', status='Статус', initiator_role='Инициатор',
    started_at='Начало', finished_at='Окончание', engine_version='Версия ядра', run_status='Статус запуска',
    total_records='Всего записей', accepted='Принято', rejected='Отклонено', pending='Не завершено',
    passed_checks='Успешные проверки', failed_checks='Неуспешные проверки', not_applicable='Неприменимо',
    execution_errors='Ошибки выполнения', critical_issues='Критические нарушения', warnings='Предупреждения',
    metric='Показатель', value='Значение', diagnostic='Диагностика', reason='Причина', rejection_reason='Причина отклонения', outcome_status='Итог записи', passed='Пройдено', failed='Не пройдено')
VALUES = {'accepted':'Принято','rejected':'Отклонено','pending':'Не завершено','passed':'Пройдено',
          'failed':'Не пройдено / сбой','not_applicable':'Неприменимо','error':'Ошибка',
          'warning':'Предупреждение','completed':'Завершён','running':'Выполняется',
          'analyst':'Аналитик','admin':'Администратор'}
TYPES = ['osm_identity','unique_osm_identity','attribute_equals','geometry_present','geometry_valid','geometry_type','attribute_present']
EXAMPLES = {'attribute_equals':{'key':'leisure','value':'park'}, 'attribute_present':{'key':'name','trim':True},
            'geometry_type':{'allowed':['Polygon','MultiPolygon']}}
STYLE = """
QMainWindow, QDialog { background: #f3f5f7; }
QWidget { font-size: 13px; color: #233346; }
QLabel#heading { font-size: 22px; font-weight: 650; color: #152c40; }
QLabel#section { font-size: 16px; font-weight: 600; }
QPushButton { background: #fff; border: 1px solid #c9d4df; border-radius: 6px; padding: 8px 13px; }
QPushButton:hover { background: #e8f0f7; }
QPushButton:disabled { color: #8d99a6; background: #e7ebef; }
QPushButton#primary { background: #236657; color: white; border: 1px solid #236657; }
QLineEdit, QComboBox, QPlainTextEdit { background: white; border: 1px solid #c9d4df; border-radius: 5px; padding: 6px; }
QTableView { background: white; alternate-background-color: #f5f8fa; border: 1px solid #dae1e7; gridline-color: #e5eaef; selection-background-color: #d3e8e1; selection-color: #152c40; }
QHeaderView::section { background: #e9eff3; padding: 7px; border: 0; border-right: 1px solid #d5dfe6; font-weight: 600; }
QTabWidget::pane { border: 1px solid #d5dfe6; background: #fff; }
QTabBar::tab { background: #e7edf1; padding: 10px 19px; margin-right: 2px; }
QTabBar::tab:selected { background: white; color: #236657; font-weight: 600; }
"""

def display(value, key=''):
    if value is None: return '—'
    if isinstance(value, bool): return 'Да' if value else 'Нет'
    if isinstance(value,(dict,list)): return json.dumps(value,ensure_ascii=False)
    if key == 'run_status' and value == 'failed': return 'Завершён с ошибкой'
    if key in ('status','run_status','outcome_status','severity','initiator_role'):
        return VALUES.get(str(value),str(value))
    return str(value)


def summary_rows(rows):
    return [{'metric':LABELS.get(k,k),'value':display(v,k)} for row in rows for k,v in row.items()]


class TableModel(QAbstractTableModel):
    def __init__(self):
        super().__init__()
        self.rows, self.fields = [], []

    def reset(self, rows):
        self.beginResetModel()
        self.rows = rows
        self.fields = list(rows[0]) if rows else []
        self.endResetModel()

    def rowCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.rows)

    def columnCount(self, parent=QModelIndex()):
        return 0 if parent.isValid() else len(self.fields)

    def data(self, index, role=Qt.ItemDataRole.DisplayRole):
        if not index.isValid(): return None
        key = self.fields[index.column()]
        value = self.rows[index.row()][key]
        if role in (Qt.ItemDataRole.DisplayRole, Qt.ItemDataRole.ToolTipRole):
            return display(value,'run_status' if key=='status' and 'engine_version' in self.fields else key)
        if role == Qt.ItemDataRole.UserRole:
            return value if isinstance(value,(int,float,str)) else display(value,key)
        return None

    def headerData(self, section, orientation, role=Qt.ItemDataRole.DisplayRole):
        if role == Qt.ItemDataRole.DisplayRole:
            return LABELS.get(self.fields[section],self.fields[section]) if orientation == Qt.Orientation.Horizontal else section+1
        return None


class Filter(QSortFilterProxyModel):
    def __init__(self):
        super().__init__()
        self.term, self.status = '', ''
        self.setSortRole(Qt.ItemDataRole.UserRole)

    def filterAcceptsRow(self, row, parent):
        item = self.sourceModel().rows[row]
        status = item.get('status',item.get('severity',''))
        return (not self.status or status == self.status) and (not self.term or any(self.term in str(v).casefold() for v in item.values()))


class Table(QWidget):
    def __init__(self, searchable=True, statuses=()):
        super().__init__()
        self.model = TableModel()
        self.proxy = Filter()
        self.proxy.setSourceModel(self.model)
        self.view = QTableView()
        self.view.setModel(self.proxy)
        self.view.setAlternatingRowColors(True)
        self.view.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        self.view.setSelectionMode(QAbstractItemView.SelectionMode.SingleSelection)
        self.view.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        self.view.setSortingEnabled(True)
        self.view.horizontalHeader().setSectionResizeMode(QHeaderView.ResizeMode.Interactive)
        self.view.horizontalHeader().setDefaultSectionSize(135)
        self.view.horizontalHeader().setStretchLastSection(True)
        self.view.verticalHeader().setVisible(False)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(0,0,0,0)
        if searchable:
            line = QHBoxLayout()
            self.search = QLineEdit(placeholderText='Поиск по значениям, названию или идентификатору')
            self.search.textChanged.connect(self.search_changed)
            line.addWidget(self.search,1)
            if statuses:
                combo = QComboBox()
                combo.addItem('Все статусы','')
                for status in statuses: combo.addItem(VALUES.get(status,status),status)
                combo.currentIndexChanged.connect(lambda _: self.status_changed(combo.currentData()))
                line.addWidget(combo)
            layout.addLayout(line)
        layout.addWidget(self.view,1)
        self.count = QLabel('Записей: 0')
        layout.addWidget(self.count)

    def search_changed(self, value):
        self.proxy.term = value.casefold().strip()
        self.proxy.invalidateFilter()
        self.update_count()

    def status_changed(self,value):
        self.proxy.status = value
        self.proxy.invalidateFilter()
        self.update_count()

    def update_count(self):
        self.count.setText(f'Показано: {self.proxy.rowCount()} из {len(self.model.rows)}')

    def set(self,rows):
        self.model.reset(rows)
        if self.model.fields == ['metric','value']:
            self.view.setColumnWidth(0,250)
        if 'rejection_reason' in self.model.fields:
            self.view.setColumnWidth(self.model.fields.index('rejection_reason'),420)
        self.update_count()

    def selected(self):
        current = self.view.selectionModel().selectedRows()
        if not current: raise ValueError('Выберите строку в таблице')
        return self.model.rows[self.proxy.mapToSource(current[0]).row()]


class RuleDialog(QDialog):
    def __init__(self,parent,current=None):
        super().__init__(parent)
        self.setWindowTitle('Новая версия правила' if current else 'Новое правило')
        self.resize(550,360)
        form = QFormLayout(self)
        self.code = QLineEdit(current['code'] if current else '')
        self.code.setReadOnly(current is not None)
        self.kind = QComboBox()
        self.kind.addItems(TYPES)
        self.params = QPlainTextEdit()
        self.params.setMaximumHeight(100)
        self.applicable = QCheckBox('Только при наличии геометрии')
        self.mandatory = QCheckBox()
        self.severity = QComboBox()
        self.severity.addItem('Критическая ошибка','error')
        self.severity.addItem('Предупреждение','warning')
        self.active = QCheckBox()
        self.active.setEnabled(current is None)
        self.kind.currentTextChanged.connect(lambda kind:self.params.setPlainText(json.dumps(EXAMPLES.get(kind,{}),ensure_ascii=False,indent=2)))
        self.kind.setCurrentText(current['check_type'] if current and current['check_type'] in TYPES else TYPES[0])
        self.params.setPlainText(json.dumps(current['parameters'] if current else EXAMPLES.get(self.kind.currentText(),{}),ensure_ascii=False,indent=2))
        if current:
            self.applicable.setChecked(current['applicability'].get('geometry_present',False))
            self.mandatory.setChecked(current['mandatory'])
            self.severity.setCurrentIndex(self.severity.findData(current['severity']))
            self.active.setChecked(current['active'])
        else:
            self.mandatory.setChecked(True)
        for label,widget in [('Код *',self.code),('Тип проверки',self.kind),('Параметры JSON',self.params),
            ('Применимость',self.applicable),('Обязательное',self.mandatory),('Критичность',self.severity),('Активно',self.active)]:
            form.addRow(label,widget)
        buttons = QDialogButtonBox(QDialogButtonBox.StandardButton.Save|QDialogButtonBox.StandardButton.Cancel)
        buttons.button(QDialogButtonBox.StandardButton.Save).setText('Сохранить')
        buttons.button(QDialogButtonBox.StandardButton.Cancel).setText('Отмена')
        buttons.accepted.connect(self.validate_input)
        buttons.rejected.connect(self.reject)
        form.addRow(buttons)

    def validate_input(self):
        try:
            code = self.code.text().strip()
            if not code: raise ValueError('Введите код правила')
            params = json.loads(self.params.toPlainText())
            if not isinstance(params,dict): raise ValueError('Параметры должны быть объектом JSON')
            self.values = (code,self.kind.currentText(),params,{'geometry_present':True} if self.applicable.isChecked() else {},
                           self.mandatory.isChecked(),self.severity.currentData(),self.active.isChecked())
        except ValueError as exc:
            QMessageBox.warning(self,'Некорректный ввод',str(exc))
            return
        self.accept()


class WorkerSignals(QObject):
    done = Signal(object)
    failed = Signal(object)

class Worker(QRunnable):
    def __init__(self,action):
        super().__init__()
        self.action = action
        self.signals = WorkerSignals()
    def run(self):
        try: self.signals.done.emit(self.action())
        except Exception as exc: self.signals.failed.emit(exc)


class MainWindow(QMainWindow):
    def __init__(self):
        super().__init__()
        self.db = None
        self.role = None
        self.run_id = None
        self.setWindowTitle('ПСУД — валидация данных OSM')
        self.resize(1280,820)
        self.setMinimumSize(900,600)
        self.setStyleSheet(STYLE)
        root = QWidget()
        self.setCentralWidget(root)
        layout = QVBoxLayout(root)
        layout.setContentsMargins(20,16,20,16)
        bar = QHBoxLayout()
        heading = QLabel('Валидация городских парков')
        heading.setObjectName('heading')
        bar.addWidget(heading,1)
        bar.addWidget(QLabel('Роль:'))
        self.role_box = QComboBox()
        for key,(title,_,_) in ROLES.items(): self.role_box.addItem(title,key)
        bar.addWidget(self.role_box)
        bar.addWidget(self.button('Подключиться',self.connect_role,primary=True))
        layout.addLayout(bar)
        self.connection = QLabel('Нет подключения')
        layout.addWidget(self.connection)
        self.tabs = QTabWidget()
        layout.addWidget(self.tabs,1)
        self.role_box.currentIndexChanged.connect(self.connect_role)
        self.statusBar().showMessage('Выберите роль и подключитесь к БД')
        self.make_datasets()
        self.make_records()
        self.make_rules()
        self.make_validation()
        self.make_reports()
        self.tabs.setEnabled(False)
        self.connect_role()

    def button(self,text,action,primary=False):
        btn = QPushButton(text)
        if primary: btn.setObjectName('primary')
        btn.clicked.connect(lambda _: self.safe(action))
        return btn

    def safe(self,action):
        try: return action()
        except Exception as exc: self.error(exc)

    def error(self,exc):
        LOG.error('Операция завершилась ошибкой (%s, SQLSTATE %s)',type(exc).__name__,getattr(exc,'sqlstate',None))
        if isinstance(exc,psycopg.Error):
            code = exc.sqlstate
            if code == '42501': msg = 'Операция запрещена для выбранной роли.'
            elif code == '23503': msg = 'Удаление или изменение запрещено: объект связан с сохранённой историей.'
            elif code == '23505': msg = 'Нарушена уникальность данных. Проверьте повторяющиеся записи или идентификаторы.'
            elif code == '23514': msg = 'Данные не удовлетворяют ограничениям целостности.'
            elif code == '22023' or code == 'P0001': msg = exc.diag.message_primary or 'Операция отклонена сервером.'
            elif isinstance(exc,psycopg.OperationalError): msg = 'Не удалось подключиться к БД. Проверьте Docker, порт и пароль роли.'
            elif code and code.startswith('22'): msg = 'Сервер отклонил формат данных.'
            else: msg = 'База данных отклонила операцию. Изменения не сохранены.'
            if code: msg += f'\nКод ошибки: {code}'
        elif isinstance(exc,(ValueError,OSError)): msg = str(exc)
        else: msg = 'Не удалось выполнить действие. Проверьте журнал запуска приложения.'
        QMessageBox.warning(self,'Операция не выполнена',msg)

    def job(self,action,on_success):
        self.centralWidget().setEnabled(False)
        self.statusBar().showMessage('Выполняется операция. Дождитесь завершения…')
        worker = Worker(action)
        self.worker = worker
        self.job_success = on_success
        self.job_running = True
        worker.signals.done.connect(self.job_done, Qt.ConnectionType.QueuedConnection)
        worker.signals.failed.connect(self.job_failed, Qt.ConnectionType.QueuedConnection)
        QThreadPool.globalInstance().start(worker)

    def finish_job(self):
        self.job_running = False
        self.centralWidget().setEnabled(True)
        self.statusBar().clearMessage()

    @Slot(object)
    def job_done(self,result):
        self.finish_job()
        self.safe(lambda:self.job_success(result))

    @Slot(object)
    def job_failed(self,exc):
        self.finish_job()
        self.error(exc)

    def closeEvent(self,event):
        if getattr(self,'job_running',False):
            self.statusBar().showMessage('Дождитесь завершения операции')
            event.ignore()
        else:
            super().closeEvent(event)

    def connect_role(self):
        self.db = None
        self.role = None
        self.tabs.setEnabled(False)
        self.connection.setText('Нет подключения')
        role = self.role_box.currentData()
        def connect():
            db = Database(role)
            identity = db.identity()
            if identity['account'] != ROLES[role][1]: raise ValueError('Неверная учётная запись БД')
            self.db, self.role = db, role
            self.connection.setText(f"{identity['database']}  |  {identity['account']}")
            for btn in (self.import_btn,self.validate_btn,self.report_btn,self.export_btn):
                btn.setEnabled(role=='analyst')
            for btn in self.admin_buttons: btn.setEnabled(role=='admin')
            self.refresh()
            self.tabs.setEnabled(True)
        self.safe(connect)

    def page(self,title):
        widget = QWidget()
        layout = QVBoxLayout(widget)
        layout.setContentsMargins(14,14,14,14)
        self.tabs.addTab(widget,title)
        return layout

    def controls(self,layout,*widgets):
        row = QHBoxLayout()
        for widget in widgets: row.addWidget(widget)
        row.addStretch()
        layout.addLayout(row)

    def make_datasets(self):
        layout = self.page('Датасеты')
        self.import_btn = self.button('Загрузить CSV',self.import_dataset,True)
        self.controls(layout,self.import_btn,self.button('Обновить',self.refresh),self.button('Открыть записи',self.open_records))
        self.datasets_table = Table()
        layout.addWidget(self.datasets_table,1)
        layout.addWidget(QLabel('Источник данных: © OpenStreetMap contributors (ODbL).'))

    def make_records(self):
        layout = self.page('Объекты')
        self.record_dataset = QComboBox()
        self.record_dataset.currentIndexChanged.connect(lambda _:self.safe(self.refresh_records))
        self.controls(layout,QLabel('Датасет:'),self.record_dataset,self.button('Карточка записи',self.record_detail))
        self.records_table = Table()
        layout.addWidget(self.records_table,1)
        self.records_table.view.doubleClicked.connect(lambda _: self.safe(self.record_detail))

    def make_rules(self):
        layout = self.page('Правила')
        self.admin_buttons = [self.button('Создать',lambda:self.edit_rule(False),True),
            self.button('Новая версия',lambda:self.edit_rule(True)),self.button('Активировать / отключить',self.toggle_rule),
            self.button('Удалить',self.delete_rule)]
        self.controls(layout,*self.admin_buttons,self.button('Обновить',self.refresh_rules))
        splitter = QSplitter(Qt.Orientation.Vertical)
        self.rules_table = Table()
        splitter.addWidget(self.rules_table)
        history = QWidget()
        history_layout = QVBoxLayout(history)
        history_layout.addWidget(QLabel('История версий выбранного правила'))
        self.versions_table = Table(False)
        history_layout.addWidget(self.versions_table)
        splitter.addWidget(history)
        splitter.setSizes([350,190])
        layout.addWidget(splitter,1)
        self.rules_table.view.selectionModel().selectionChanged.connect(lambda *_: self.safe(self.refresh_versions))

    def make_validation(self):
        layout = self.page('Валидация')
        self.validate_dataset = QComboBox()
        self.validate_btn = self.button('Запустить валидацию',self.run_validation,True)
        self.controls(layout,QLabel('Датасет:'),self.validate_dataset,self.validate_btn)
        label=QLabel('Проверяются активные версии правил на момент запуска. Каждый запуск сохраняется отдельно.')
        label.setWordWrap(True)
        layout.addWidget(label)
        self.launch_summary = Table(False)
        layout.addWidget(self.launch_summary,1)
        self.controls(layout,self.button('Открыть отчёты',lambda:self.tabs.setCurrentIndex(4)))

    def make_reports(self):
        layout = self.page('Отчёты')
        self.report_btn = self.button('Сохранить отчёт JSON',self.export_report)
        self.export_btn = self.button('Допущенные записи CSV',self.export_accepted,True)
        self.controls(layout,self.button('Обновить историю',self.refresh_runs),self.report_btn,self.export_btn)
        self.runs_table = Table(True,('completed','failed','running'))
        self.runs_table.view.selectionModel().selectionChanged.connect(lambda *_:self.safe(self.load_selected_run))
        self.runs_table.view.setMinimumHeight(155)
        splitter = QSplitter(Qt.Orientation.Vertical)
        splitter.addWidget(self.runs_table)
        details = QWidget()
        detail_layout = QVBoxLayout(details)
        self.report_title = QLabel('Выберите запуск')
        self.report_title.setObjectName('section')
        detail_layout.addWidget(self.report_title)
        tabs = QTabWidget()
        self.report_tables = {}
        for key,title,statuses in [('summary','Сводка',()),('rule_stats','По правилам',()),('outcomes','Итоги записей',('accepted','rejected','pending')),
            ('checks','Отдельные проверки',('passed','failed','not_applicable','error')),('issues','Нарушения',('error','warning'))]:
            table = Table(key!='summary',statuses)
            self.report_tables[key] = table
            tabs.addTab(table,title)
        detail_layout.addWidget(tabs,1)
        splitter.addWidget(details)
        splitter.setSizes([200,400])
        layout.addWidget(splitter,1)

    def refresh(self):
        rows = self.db.datasets()
        self.datasets_table.set(rows)
        for combo in (self.record_dataset,self.validate_dataset):
            previous=combo.currentData()
            combo.blockSignals(True)
            combo.clear()
            for row in rows:
                combo.addItem(f"{row['version']}  ·  {row['record_count']} записей",row['dataset_id'])
            index=combo.findData(previous)
            if index>=0: combo.setCurrentIndex(index)
            combo.blockSignals(False)
        self.refresh_records()
        self.refresh_rules()
        self.refresh_runs()
        self.launch_summary.set([])

    def refresh_records(self):
        dataset=self.record_dataset.currentData()
        self.records_table.set(self.db.records(dataset) if self.db and dataset is not None else [])

    def open_records(self):
        self.record_dataset.setCurrentIndex(self.record_dataset.findData(self.datasets_table.selected()['dataset_id']))
        self.tabs.setCurrentIndex(1)

    def record_detail(self):
        record = self.db.record_detail(self.records_table.selected()['record_id'])
        dialog=QDialog(self)
        dialog.setWindowTitle('Карточка записи')
        dialog.resize(780,600)
        layout=QVBoxLayout(dialog)
        text=QPlainTextEdit(json.dumps(record,ensure_ascii=False,indent=2,default=str))
        text.setReadOnly(True)
        layout.addWidget(text)
        layout.addWidget(self.button('Закрыть',dialog.accept))
        dialog.exec()

    def import_dataset(self):
        csv_path,_=QFileDialog.getOpenFileName(self,'Нормализованный CSV',str(ROOT/'parsing-osm/data/normalized'),'CSV (*.csv)')
        if not csv_path: return
        meta_path,_=QFileDialog.getOpenFileName(self,'Метаданные датасета',str(Path(csv_path).parent),'JSON (*.json)')
        if not meta_path: return
        db=self.db
        def action():
            received,version,rows=load_dataset(csv_path,meta_path)
            return db.register(received,version,rows),version,len(rows)
        def done(result):
            dataset,version,count=result
            self.refresh()
            QMessageBox.information(self,'Датасет зарегистрирован',f'{version}\nЗаписей: {count}\nID: {dataset}')
        self.job(action,done)

    def refresh_rules(self):
        self.rules_table.set(self.db.rules())
        self.versions_table.set([])

    def refresh_versions(self):
        if not self.db or not self.rules_table.view.selectionModel().selectedRows():
            self.versions_table.set([])
            return
        self.versions_table.set(self.db.versions(self.rules_table.selected()['rule_id']))

    def edit_rule(self,editing):
        current=self.rules_table.selected() if editing else None
        dialog=RuleDialog(self,current)
        if dialog.exec()!=QDialog.DialogCode.Accepted: return
        if not editing and any(row['code']==dialog.values[0] for row in self.db.rules()):
            raise ValueError('Правило с таким кодом существует. Используйте «Новая версия».')
        self.db.save_rule(*dialog.values)
        self.refresh_rules()
        QMessageBox.information(self,'Правило сохранено','Новая версия добавлена. Прежние версии не изменены.')

    def toggle_rule(self):
        row=self.rules_table.selected()
        self.db.activate(row['rule_id'],not row['active'])
        self.refresh_rules()
        self.statusBar().showMessage('Активность правила изменена',5000)

    def delete_rule(self):
        row=self.rules_table.selected()
        if QMessageBox.question(self,'Удаление правила',f"Удалить правило {row['code']} и его версии? Использованные правила защищены БД.",
            QMessageBox.StandardButton.Yes|QMessageBox.StandardButton.No,QMessageBox.StandardButton.No)!=QMessageBox.StandardButton.Yes: return
        self.db.delete_rule(row['rule_id'])
        self.refresh_rules()
        QMessageBox.information(self,'Удаление','Неиспользованное правило удалено.')

    def run_validation(self):
        dataset=self.validate_dataset.currentData()
        if dataset is None: raise ValueError('Выберите датасет')
        db=self.db
        def done(run):
            summary=self.db.summary(run)
            self.refresh_runs()
            self.launch_summary.set(summary_rows(summary))
            self.select_run(run)
            status=summary[0]['run_status'] if summary else 'unknown'
            QMessageBox.information(self,'Запуск сохранён',f'Запуск № {run}. Статус: {display(status,"run_status")}.')
        self.job(lambda:db.validate(dataset),done)

    def refresh_runs(self):
        previous=self.run_id
        self.runs_table.set(self.db.runs())
        self.run_id=None
        self.report_title.setText('Выберите запуск')
        for table in self.report_tables.values(): table.set([])
        if previous is not None: self.select_run(previous)

    def select_run(self,run):
        for i,row in enumerate(self.runs_table.model.rows):
            if row['run_id']==run:
                idx=self.runs_table.proxy.mapFromSource(self.runs_table.model.index(i,0))
                if idx.isValid(): self.runs_table.view.selectRow(idx.row())
                break

    def load_selected_run(self):
        if not self.db or not self.runs_table.view.selectionModel().selectedRows():
            self.run_id=None
            self.report_title.setText('Выберите запуск')
            for table in self.report_tables.values(): table.set([])
            return
        selected=self.runs_table.selected()
        run=selected['run_id']
        self.run_id=None
        for table in self.report_tables.values(): table.set([])
        self.report_title.setText(f"Запуск № {run} · {selected['version']}")
        for key,table in self.report_tables.items():
            rows=getattr(self.db,key)(run)
            table.set(summary_rows(rows) if key=='summary' else rows)
        self.run_id=run

    def export_report(self):
        if self.run_id is None: raise ValueError('Выберите запуск')
        path,_=QFileDialog.getSaveFileName(self,'Сохранить отчёт',f'report_run_{self.run_id}.json','JSON (*.json)')
        if path:
            report={key:getattr(self.db,key)(self.run_id) for key in self.report_tables}
            report['run']=self.runs_table.selected()
            report['attribution']='© OpenStreetMap contributors, ODbL'
            write_json(path,report)
            QMessageBox.information(self,'Отчёт сохранён',path)

    def export_accepted(self):
        if self.run_id is None: raise ValueError('Выберите запуск')
        if self.runs_table.selected()['status']!='completed': raise ValueError('Допущенный набор доступен только для завершённого запуска.')
        rows=self.db.accepted(self.run_id)
        path,_=QFileDialog.getSaveFileName(self,'Экспорт допущенных записей',f'accepted_run_{self.run_id}.csv','CSV (*.csv)')
        if path:
            fields=['run_id','dataset_id','source','version','received_at','row_number','osm_type','osm_id','attributes','geometry_wkt','geometry_srid','attribution']
            write_csv(path,rows,fields)
            QMessageBox.information(self,'Экспорт завершён',f'Сохранено записей: {len(rows)}\n{path}\nИсточник: OpenStreetMap contributors (ODbL).')
