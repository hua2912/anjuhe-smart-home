#include "components.h"
#include "lcd.h"


int lcd_menu_init(void)
{
    return 0;
}


int lcd_menu_draw(lcd_menu_t *menu)
{
    // printf(">>__%s\n",__func__);
    if(menu == NULL) {
        return -1;
    }

    /* 纯文字界面：不绘制图标，选中态只用底色区分 */
    lcd_show_text(menu->base_x, menu->base_y, menu->text.name, menu->text.fc,
        menu->is_selected?LCD_BROWN: menu->text.bc, menu->text.font_size, 0);
    return 0;
}

int lcd_menu_show(lcd_menu_t *menus[] , int menu_num){

      for(int i = 0;i<menu_num;i++){
        lcd_menu_draw(menus[i]);

    }
}
void lcd_menu_update(lcd_menu_t *menus[] , int menu_num,int  lcd_menu_selected_index){

      for (int i=0;i<menu_num;i++){
        if(i == lcd_menu_selected_index){

            lcd_menu_select(menus[i]);
        }else{
            lcd_menu_unselect(menus[i]);
        
        }
    }
}


int lcd_menu_select(lcd_menu_t *menu){
    menu->is_selected = true;
    return 0;
}
int lcd_menu_unselect(lcd_menu_t *menu){
    menu->is_selected = false;
    return 0;
}

int lcd_menu_entry(lcd_menu_t *menu){
    if(menu == NULL) {
        return -1;
    }
    if(menu->enterFunc != NULL) {
        menu->enterFunc(menu);
    }
    
}

int lcd_db_draw(lcd_display_board_t *db){

    //  printf(">>__%s\n",__func__);
    if(db == NULL) {
        return -1;
    }

    /* 纯文字界面：不绘制图标 */
    lcd_show_text(db->base_x, db->base_y, db->text.name, db->text.fc,
        db->text.bc, db->text.font_size, 0);

    return 0;
}

int lcd_db_show(lcd_display_board_t *lcd_dbs[] , int db_num){
    
      for(int i = 0;i<db_num;i++){
        lcd_display_board_t *db = lcd_dbs[i];
        lcd_db_draw(db);

    }
}



